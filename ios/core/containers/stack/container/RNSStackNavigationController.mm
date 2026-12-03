#import "RNSStackNavigationController.h"
#import "RNSAssert.h"
#import "RNSContainer.h"
#import "RNSContainerItem.h"
#import "RNSDefines.h"
#import "RNSLog.h"
#import "RNSParentContainerItemRegistry.h"
#import "RNSStackNavigationBar.h"
#import "RNSStackOperation.h"
#import "RNSStackScreenController.h"
#import "RNSStackScreenHeaderCoordinator.h"
#import "RNSViewControllerViewLifecycleEventsObserver.h"
#import "RNSViewFrameChangeDelegate.h"

@interface RNSStackNavigationController ()
- (BOOL)shouldPreventNativePopToController:(UIViewController *)controller;
- (BOOL)topScreenRefusesContentPop;
- (void)logSwipeRecognizers:(NSString *)reason;
@end

// TEMPORARY (INFRA-1698): back-swipe diagnostics for a device run. Remove before merging.
// The latest lines are mirrored into the accessibility label of a view on the key window
// (identifier "rns-swipe-log", 4x4 at alpha 0.02), because iOS device logs are not available in the lab.
static void RNSSwipeLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void RNSSwipeLog(NSString *format, ...)
{
  va_list arguments;
  va_start(arguments, format);
  NSString *line = [[NSString alloc] initWithFormat:format arguments:arguments];
  va_end(arguments);
  NSLog(@"[RNS-SWIPE] %@", line);

  static NSMutableArray<NSString *> *lines;
  static UIView *mirror;
  if (lines == nil) {
    lines = [NSMutableArray new];
  }
  [lines addObject:line];
  while (lines.count > 16) {
    [lines removeObjectAtIndex:0];
  }
  UIWindow *keyWindow = nil;
  for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
    if ([scene isKindOfClass:UIWindowScene.class] && ((UIWindowScene *)scene).keyWindow != nil) {
      keyWindow = ((UIWindowScene *)scene).keyWindow;
      break;
    }
  }
  if (keyWindow == nil) {
    return;
  }
  if (mirror == nil) {
    // XCUITest drops elements that are tiny, transparent or alpha 0 from its tree.
    mirror = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 4, 4)];
    mirror.backgroundColor = UIColor.blackColor;
    mirror.alpha = 0.02;
    mirror.userInteractionEnabled = NO;
    mirror.isAccessibilityElement = YES;
    mirror.accessibilityIdentifier = @"rns-swipe-log";
  }
  if (mirror.superview != keyWindow) {
    [keyWindow addSubview:mirror];
  }
  [keyWindow bringSubviewToFront:mirror];
  mirror.accessibilityLabel = [@"[RNS-SWIPE] " stringByAppendingString:[lines componentsJoinedByString:@" | "]];
}
#define RNS_SWIPE_LOG(format, ...) RNSSwipeLog(format, ##__VA_ARGS__)

#if !TARGET_OS_TV
/**
 * Wraps UIKit's own delegate of a back gesture recognizer: refuses the gesture when the pop it would start is
 * prevented, and forwards everything else to the original delegate.
 */
@interface RNSStackPopGestureDelegate : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, weak) RNSStackNavigationController *navigationController;
@property (nonatomic, weak) id<UIGestureRecognizerDelegate> originalDelegate;
@property (nonatomic, copy) NSString *name;
@end

@implementation RNSStackPopGestureDelegate {
  // Where the latest touch this recognizer received started, in its view.
  CGPoint _touchStart;
  BOOL _hasTouchStart;
}

// Close to the system back-swipe width, so a content pop refused over the content still starts from the edge.
static const CGFloat RNSStackEdgePopWidth = 24;

/**
 * Whether the top screen hides the system back button behind its own Back. UIKit's delegate refuses the back swipe
 * for such a screen, on both recognizers and in more than one callback, so it is answered here instead.
 */
- (BOOL)topScreenReplacedBackButton
{
  RNSStackNavigationController *navigation = self.navigationController;
  UIViewController *top = navigation.topViewController;
  return navigation.viewControllers.count > 1 && navigation.transitionCoordinator == nil &&
      [top isKindOfClass:RNSStackScreenController.class] &&
      static_cast<RNSStackScreenController *>(top).backButtonReplaced;
}

- (NSString *)topScreenDescription
{
  UIViewController *top = self.navigationController.topViewController;
  if (![top isKindOfClass:RNSStackScreenController.class]) {
    return NSStringFromClass(top.class);
  }
  auto *screen = static_cast<RNSStackScreenController *>(top);
  return [NSString stringWithFormat:@"%@ replaced=%d contentPop=%d hidesBack=%d left=%lu",
                                    screen.configProvider.screenKey,
                                    screen.backButtonReplaced,
                                    screen.allowsContentPopGesture,
                                    top.navigationItem.hidesBackButton,
                                    (unsigned long)top.navigationItem.leftBarButtonItems.count];
}

/**
 * The distance from the leading edge at which the touch started. On iOS 26 the edge swipe arrives through the
 * content pop recognizer too, so refusing every content pop would also refuse the edge.
 */
- (CGFloat)touchStartDistanceFromLeadingEdge:(UIGestureRecognizer *)gestureRecognizer
{
  UIView *view = gestureRecognizer.view;
  if (view == nil || !_hasTouchStart) {
    return CGFLOAT_MAX;
  }
  BOOL rtl = view.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
  return rtl ? CGRectGetWidth(view.bounds) - _touchStart.x : _touchStart.x;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer
{
  // -1 when UIKit's delegate was not asked.
  int original = -1;
  BOOL result = [self decideShouldBegin:gestureRecognizer original:&original];
  RNS_SWIPE_LOG(@"shouldBegin %@ class=%@ enabled=%d start=%.1f original=%d result=%d top=[%@]",
                self.name,
                NSStringFromClass(gestureRecognizer.class),
                gestureRecognizer.enabled,
                [self touchStartDistanceFromLeadingEdge:gestureRecognizer],
                original,
                result,
                [self topScreenDescription]);
  return result;
}

- (BOOL)decideShouldBegin:(UIGestureRecognizer *)gestureRecognizer original:(int *)original
{
  RNSStackNavigationController *navigation = self.navigationController;
  if (navigation.viewControllers.count < 2) {
    return NO;
  }
#if RNS_IPHONE_OS_VERSION_AVAILABLE(26_0)
  if (@available(iOS 26.0, *)) {
    if (gestureRecognizer == navigation.interactiveContentPopGestureRecognizer &&
        [navigation topScreenRefusesContentPop] &&
        [self touchStartDistanceFromLeadingEdge:gestureRecognizer] > RNSStackEdgePopWidth) {
      return NO;
    }
  }
#endif // RNS_IPHONE_OS_VERSION_AVAILABLE(26_0)
  UIViewController *destination = navigation.viewControllers[navigation.viewControllers.count - 2];
  if ([navigation shouldPreventNativePopToController:destination]) {
    return NO;
  }
  *original = ![self.originalDelegate respondsToSelector:@selector(gestureRecognizerShouldBegin:)] ||
      [self.originalDelegate gestureRecognizerShouldBegin:gestureRecognizer];
  return [self topScreenReplacedBackButton] || *original;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch
{
  _touchStart = [touch locationInView:gestureRecognizer.view];
  _hasTouchStart = YES;
  BOOL original = ![self.originalDelegate respondsToSelector:_cmd] ||
      [self.originalDelegate gestureRecognizer:gestureRecognizer shouldReceiveTouch:touch];
  BOOL result = [self topScreenReplacedBackButton] || original;
  RNS_SWIPE_LOG(@"shouldReceiveTouch %@ x=%.1f width=%.1f original=%d result=%d top=[%@]",
                self.name,
                _touchStart.x,
                CGRectGetWidth(gestureRecognizer.view.bounds),
                original,
                result,
                [self topScreenDescription]);
  if ([self.name isEqualToString:@"edge"]) {
    [self.navigationController logSwipeRecognizers:@"touch"];
  }
  return result;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveEvent:(UIEvent *)event
{
  if ([self topScreenReplacedBackButton]) {
    return YES;
  }
  if ([self.originalDelegate respondsToSelector:_cmd]) {
    return [self.originalDelegate gestureRecognizer:gestureRecognizer shouldReceiveEvent:event];
  }
  return YES;
}

- (BOOL)respondsToSelector:(SEL)selector
{
  return [super respondsToSelector:selector] || [self.originalDelegate respondsToSelector:selector];
}

- (id)forwardingTargetForSelector:(SEL)selector
{
  return self.originalDelegate;
}

@end
#endif // !TARGET_OS_TV

@implementation RNSStackNavigationController {
  NSMutableArray<RNSPushOperation *> *_Nonnull _pendingPushOperations;
  NSMutableArray<RNSPopOperation *> *_Nonnull _pendingPopOperations;
  RNSParentContainerItemRegistry *_Nonnull _parentContainerRegistry;
  // Pops requested by React are never prevented, only the ones UIKit starts.
  BOOL _performingReactUpdate;
#if !TARGET_OS_TV
  NSMutableDictionary<NSString *, UIBarButtonItem *> *_Nullable _toolbarIconButtons;
  RNSStackPopGestureDelegate *_Nullable _edgePopGestureDelegate;
  RNSStackPopGestureDelegate *_Nullable _contentPopGestureDelegate;
#endif // !TARGET_OS_TV

  UIViewController *_Nullable _emptyStackController;
  BOOL _waitingForTransition;
}

- (instancetype)init
{
#if !TARGET_OS_TV
  self = [super initWithNavigationBarClass:RNSStackNavigationBar.class toolbarClass:nil];
#else // !TARGET_OS_TV
  self = [super init];
#endif // !TARGET_OS_TV
  if (self != nil) {
    _navigationBarCoordinator = [RNSStackNavigationBarCoordinator new];
    [_navigationBarCoordinator initializeNavigationBarOfNavigationController:self];
    [self initState];
  }
  return self;
}

- (void)viewDidLoad
{
  [super viewDidLoad];
#if !TARGET_OS_TV
  _edgePopGestureDelegate = [RNSStackPopGestureDelegate new];
  _edgePopGestureDelegate.navigationController = self;
  _edgePopGestureDelegate.name = @"edge";
  _edgePopGestureDelegate.originalDelegate = self.interactivePopGestureRecognizer.delegate;
  self.interactivePopGestureRecognizer.delegate = _edgePopGestureDelegate;
  [self.interactivePopGestureRecognizer addTarget:self action:@selector(popGestureRecognizerDidChangeState:)];
#if RNS_IPHONE_OS_VERSION_AVAILABLE(26_0)
  if (@available(iOS 26.0, *)) {
    _contentPopGestureDelegate = [RNSStackPopGestureDelegate new];
    _contentPopGestureDelegate.navigationController = self;
    _contentPopGestureDelegate.name = @"content";
    _contentPopGestureDelegate.originalDelegate = self.interactiveContentPopGestureRecognizer.delegate;
    self.interactiveContentPopGestureRecognizer.delegate = _contentPopGestureDelegate;
    [self.interactiveContentPopGestureRecognizer addTarget:self
                                                    action:@selector(popGestureRecognizerDidChangeState:)];
  }
#endif // RNS_IPHONE_OS_VERSION_AVAILABLE(26_0)
#endif // !TARGET_OS_TV
}

- (void)initState
{
  _pendingPushOperations = [NSMutableArray array];
  _pendingPopOperations = [NSMutableArray array];
  _parentContainerRegistry = [RNSParentContainerItemRegistry new];
}

#if !TARGET_OS_TV
- (UIBarButtonItem *)toolbarIconButtonForIdentifier:(NSString *)identifier
{
  if (_toolbarIconButtons == nil) {
    _toolbarIconButtons = [NSMutableDictionary new];
  }
  UIBarButtonItem *button = _toolbarIconButtons[identifier];
  if (button == nil) {
    button = [[UIBarButtonItem alloc] initWithTitle:nil style:UIBarButtonItemStylePlain target:nil action:nil];
    _toolbarIconButtons[identifier] = button;
  }
  return button;
}
#endif // !TARGET_OS_TV

#if !TARGET_OS_TV
- (void)popGestureRecognizerDidChangeState:(UIGestureRecognizer *)gestureRecognizer
{
  if (gestureRecognizer.state != UIGestureRecognizerStateChanged) {
    RNS_SWIPE_LOG(@"state %@ %ld",
                  gestureRecognizer == self.interactivePopGestureRecognizer ? @"edge" : @"content",
                  (long)gestureRecognizer.state);
  }
  if (gestureRecognizer.state == UIGestureRecognizerStateBegan) {
    [_popGestureObserver stackNavigationController:self popGestureDidBegin:gestureRecognizer];
  }
}
#endif // !TARGET_OS_TV

#pragma mark - Native dismissal prevention

/**
 * The screen that prevents its native dismissal in `controller`, or in the stack nested in it: a parent screen can be
 * popped while its nested stack shows the guarded screen.
 */
- (nullable RNSStackScreenController *)preventingScreenInController:(nullable UIViewController *)controller
{
  if ([controller isKindOfClass:RNSStackScreenController.class]) {
    auto *screenController = static_cast<RNSStackScreenController *>(controller);
    if (screenController.preventsNativeDismiss) {
      return screenController;
    }
  }
  if ([controller conformsToProtocol:@protocol(RNSContainerItem)]) {
    id<RNSContainer> nested = [(id<RNSContainerItem>)controller resolveNestedContainer];
    if ([nested isKindOfClass:UINavigationController.class]) {
      return [self preventingScreenInController:static_cast<UINavigationController *>(nested).topViewController];
    }
  }
  return nil;
}

/**
 * Whether the screen on top, or on top of a stack nested in it, turned off the content back swipe, so pans over its
 * content stay with the content.
 */
- (BOOL)topScreenRefusesContentPop
{
  UIViewController *controller = self.topViewController;
  while (controller != nil) {
    if ([controller isKindOfClass:RNSStackScreenController.class] &&
        !static_cast<RNSStackScreenController *>(controller).allowsContentPopGesture) {
      return YES;
    }
    if (![controller conformsToProtocol:@protocol(RNSContainerItem)]) {
      return NO;
    }
    id<RNSContainer> nested = [(id<RNSContainerItem>)controller resolveNestedContainer];
    controller = [nested isKindOfClass:UINavigationController.class]
        ? static_cast<UINavigationController *>(nested).topViewController
        : nil;
  }
  return NO;
}

/**
 * Whether a native pop to `controller` is refused, because one of the screens it would remove prevents its native
 * dismissal. That screen is notified.
 */
- (BOOL)shouldPreventNativePopToController:(UIViewController *)controller
{
  if (_performingReactUpdate) {
    return NO;
  }
  NSUInteger destinationIndex = [self.viewControllers indexOfObject:controller];
  if (destinationIndex == NSNotFound) {
    return NO;
  }
  for (NSUInteger index = self.viewControllers.count; index > destinationIndex + 1; index--) {
    RNSStackScreenController *screenController = [self preventingScreenInController:self.viewControllers[index - 1]];
    if (screenController != nil) {
      [screenController notifyNativeDismissPrevented];
      return YES;
    }
  }
  return NO;
}

#pragma mark - Navigation

/**
 * UIKit reads the toolbar items of the incoming screen when the transition starts, so they are applied first.
 */
- (void)prepareToolbarForController:(nullable UIViewController *)controller
{
#if !TARGET_OS_TV
  if ([controller isKindOfClass:RNSStackScreenController.class]) {
    [static_cast<RNSStackScreenController *>(controller).headerCoordinator applyToolbarItemsInNavigationController:self];
  }
#endif // !TARGET_OS_TV
}

- (void)pushViewController:(UIViewController *)viewController animated:(BOOL)animated
{
  [self prepareToolbarForController:viewController];
  [super pushViewController:viewController animated:animated];
  __weak RNSStackNavigationController *weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    [weakSelf logSwipeRecognizers:@"pushed"];
  });
}

- (void)logSwipeRecognizers:(NSString *)reason
{
  UIViewController *top = self.topViewController;
  NSMutableArray<NSString *> *recognizers = [NSMutableArray new];
  for (UIGestureRecognizer *recognizer in self.view.gestureRecognizers) {
    NSString *role = recognizer == self.interactivePopGestureRecognizer ? @"edge" : @"other";
#if RNS_IPHONE_OS_VERSION_AVAILABLE(26_0)
    if (@available(iOS 26.0, *)) {
      if (recognizer == self.interactiveContentPopGestureRecognizer) {
        role = @"content";
      }
    }
#endif // RNS_IPHONE_OS_VERSION_AVAILABLE(26_0)
    [recognizers addObject:[NSString stringWithFormat:@"%@:%@ en=%d st=%ld del=%@",
                                                      role,
                                                      NSStringFromClass(recognizer.class),
                                                      recognizer.enabled,
                                                      (long)recognizer.state,
                                                      NSStringFromClass([recognizer.delegate class])]];
  }
  RNS_SWIPE_LOG(@"%@ stack=%lu top=%@ hidesBack=%d left=%lu recognizers=[%@]",
                reason,
                (unsigned long)self.viewControllers.count,
                NSStringFromClass(top.class),
                top.navigationItem.hidesBackButton,
                (unsigned long)top.navigationItem.leftBarButtonItems.count,
                [recognizers componentsJoinedByString:@"; "]);
}

- (UIViewController *)popViewControllerAnimated:(BOOL)animated
{
  if (self.viewControllers.count > 1) {
    UIViewController *destination = self.viewControllers[self.viewControllers.count - 2];
    if ([self shouldPreventNativePopToController:destination]) {
      return nil;
    }
    [self prepareToolbarForController:destination];
  }
  return [super popViewControllerAnimated:animated];
}

- (NSArray<UIViewController *> *)popToViewController:(UIViewController *)viewController animated:(BOOL)animated
{
  if ([self shouldPreventNativePopToController:viewController]) {
    return nil;
  }
  [self prepareToolbarForController:viewController];
  return [super popToViewController:viewController animated:animated];
}

- (NSArray<UIViewController *> *)popToRootViewControllerAnimated:(BOOL)animated
{
  if ([self shouldPreventNativePopToController:self.viewControllers.firstObject]) {
    return nil;
  }
  [self prepareToolbarForController:self.viewControllers.firstObject];
  return [super popToRootViewControllerAnimated:animated];
}

/**
 * A screen without a config provider, e.g. the root of a plain Split column, animates by default.
 */
- (BOOL)animatesPushOf:(RNSStackScreenController *)screenController
{
  id<RNSStackContainerItemConfigProviding> configProvider = screenController.configProvider;
  return configProvider == nil || configProvider.animatesPush;
}

#pragma mark - Empty stack

- (void)setAllowsEmptyStack:(BOOL)allowsEmptyStack
{
  _allowsEmptyStack = allowsEmptyStack;
  if (allowsEmptyStack) {
    if (_emptyStackController == nil) {
      _emptyStackController = [UIViewController new];
    }
    if (self.viewControllers.count == 0) {
      [self setViewControllers:@[ _emptyStackController ] animated:NO];
    }
  } else if (self.topViewController == _emptyStackController) {
    [self setViewControllers:@[] animated:NO];
  }
}

- (BOOL)isStackEmpty
{
  return self.viewControllers.count == 0 || self.topViewController == _emptyStackController;
}

#pragma mark-- Layout

- (void)viewDidLayoutSubviews
{
  [super viewDidLayoutSubviews];
  [_navigationBarFrameChangeDelegate viewFrameDidChange:self.navigationBar];
  [_viewFrameChangeDelegate viewFrameDidChange:self.view];
}

#pragma mark - View lifecycle events

- (void)viewWillAppear:(BOOL)animated
{
  [super viewWillAppear:animated];
  [_viewLifecycleEventsObserver viewControllerViewWillAppear:self];
}

- (void)viewDidAppear:(BOOL)animated
{
  [super viewDidAppear:animated];
  [_viewLifecycleEventsObserver viewControllerViewDidAppear:self];
}

- (void)viewWillDisappear:(BOOL)animated
{
  [super viewWillDisappear:animated];
  [_viewLifecycleEventsObserver viewControllerViewWillDisappear:self];
}

- (void)viewDidDisappear:(BOOL)animated
{
  [super viewDidDisappear:animated];
  [_viewLifecycleEventsObserver viewControllerViewDidDisappear:self];
}

#pragma mark - RNSContainer

- (nullable UIScrollView *)resolveCurrentContentScrollView
{
  // We assume `topViewController` corresponds to the currently presented screen.
  UIViewController *topController = self.topViewController;
  if (![topController isKindOfClass:RNSStackScreenController.class]) {
    return nil;
  }
  return [static_cast<RNSStackScreenController *>(topController) findContentScrollView];
}

- (void)attachToParentContainerItem
{
  [_parentContainerRegistry attachContainer:self];
}

- (void)detachFromParentContainerItem
{
  [_parentContainerRegistry detachContainer:self];
}

#pragma mark - View controller containment

- (void)didMoveToParentViewController:(UIViewController *)parent
{
  [super didMoveToParentViewController:parent];

  if (parent != nil) {
    [self attachToParentContainerItem];
  } else {
    [self detachFromParentContainerItem];
  }
}

- (BOOL)hasPendingOperations
{
  return _pendingPushOperations.count > 0 || _pendingPopOperations.count > 0;
}

- (void)enqueuePushOperation:(nonnull RNSStackScreenController *)screenController
{
  RNSPushOperation *operation = [[RNSPushOperation alloc] initWithScreenController:screenController];
  [_pendingPushOperations addObject:operation];
}

- (void)enqueuePopOperation:(nonnull RNSStackScreenController *)screenController
{
  RNSPopOperation *operation = [[RNSPopOperation alloc] initWithScreenController:screenController];
  [_pendingPopOperations addObject:operation];
}

#pragma mark - RNSContainerTransactionSupporting

- (void)beginTransaction
{
  // noop
}

- (void)commitTransaction
{
  // NOTE: We consider UINavigationController.viewControllers to be part of
  // the internal state of our stack implementation and expect it to be
  // *synchronously* updated by UIKit while we perform our pop and push operations
  //
  // The assertions below work under this assumption

  if (![self hasPendingOperations] || _waitingForTransition) {
    return;
  }

  id<UIViewControllerTransitionCoordinator> coordinator = self.transitionCoordinator;
  if (_allowsEmptyStack && coordinator != nil) {
    // UIKit can ignore pops while the Split shows or hides the column. The operations wait for the transition.
    _waitingForTransition = YES;
    __weak auto weakSelf = self;
    [coordinator animateAlongsideTransition:nil
                                 completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
                                   dispatch_async(dispatch_get_main_queue(), ^{
                                     auto strongSelf = weakSelf;
                                     if (strongSelf != nil) {
                                       strongSelf->_waitingForTransition = NO;
                                       [strongSelf commitTransaction];
                                     }
                                   });
                                 }];
    return;
  }

  [self dropOperationsOfScreensAttachedAndDetachedWhileWaiting];

  _performingReactUpdate = YES;
  if (_pendingPopOperations.count > 0 && _pendingPushOperations.count > 0) {
    // One React replacement must be one UIKit transition. Starting a push while
    // the final pop animates can leave the old screen visible with the new stack.
    NSMutableArray<UIViewController *> *controllers = [self.viewControllers mutableCopy];
    for ([[maybe_unused]] RNSPopOperation *op in _pendingPopOperations) {
      // The pushes below refill the stack, so a replacement may pop the root screen.
      RNSAssert(controllers.count > 0, @"[RNScreens] Attempt to pop a screen from an empty stack");
      RNSAssert(controllers.lastObject == static_cast<UIViewController *>(op.screenController),
                @"[RNScreens] Attempt to pop non-top screen");
      [controllers removeLastObject];
    }
    if (_emptyStackController != nil) {
      // The placeholder must not appear in the back stack of the first real screen.
      [controllers removeObject:_emptyStackController];
    }
    for (RNSPushOperation *op in _pendingPushOperations) {
      [controllers addObject:op.screenController];
    }
    [self prepareToolbarForController:controllers.lastObject];
    [self setViewControllers:controllers
                    animated:[self animatesPushOf:_pendingPushOperations.lastObject.screenController]];
  } else {
    for (RNSPopOperation *op in _pendingPopOperations) {
      RNSAssert(_allowsEmptyStack ? !self.isStackEmpty : [self.viewControllers count] > 1,
                @"[RNScreens] Attempt to pop last screen from the stack");
      RNSAssert(self.topViewController == static_cast<UIViewController *>(op.screenController),
                @"[RNScreens] Attempt to pop non-top screen");
      if (_allowsEmptyStack && self.viewControllers.count == 1) {
        // UIKit cannot show an empty navigation controller in a collapsed Split.
        [self setViewControllers:@[ _emptyStackController ] animated:NO];
      } else {
        // Intermediate pops must finish synchronously before the final transition starts.
        [self popViewControllerAnimated:op == _pendingPopOperations.lastObject];
      }
    }

    for (RNSPushOperation *op in _pendingPushOperations) {
      if (_allowsEmptyStack && self.isStackEmpty) {
        // The first screen is the root, so the placeholder must not appear in its back stack.
        [self prepareToolbarForController:op.screenController];
        [self setViewControllers:@[ op.screenController ] animated:NO];
      } else {
        [self pushViewController:op.screenController
                        animated:op == _pendingPushOperations.lastObject && [self animatesPushOf:op.screenController]];
      }
    }
  }

  RNSAssert(_allowsEmptyStack || [self.viewControllers count] > 0,
            @"[RNScreens] Stack should never be empty after updates");
  _performingReactUpdate = NO;

  [self dumpStackModel];

  [_pendingPopOperations removeAllObjects];
  [_pendingPushOperations removeAllObjects];
}

/**
 * A screen attached and detached again while the operations waited for a transition has a push and a pop pending,
 * but it never got on the stack. Both are dropped, as the pop would not find it.
 */
- (void)dropOperationsOfScreensAttachedAndDetachedWhileWaiting
{
  NSMutableArray<RNSPopOperation *> *droppedPops = [NSMutableArray array];
  NSMutableArray<RNSPushOperation *> *droppedPushes = [NSMutableArray array];
  for (RNSPopOperation *pop in _pendingPopOperations) {
    if ([self.viewControllers containsObject:pop.screenController]) {
      continue;
    }
    for (RNSPushOperation *push in _pendingPushOperations) {
      if (push.screenController == pop.screenController && ![droppedPushes containsObject:push]) {
        [droppedPops addObject:pop];
        [droppedPushes addObject:push];
        break;
      }
    }
  }
  [_pendingPopOperations removeObjectsInArray:droppedPops];
  [_pendingPushOperations removeObjectsInArray:droppedPushes];
}

#pragma mark - Debug

- (void)dumpStackModel
{
#ifdef RNS_DEBUG_LOGGING
  RNSLogD(@"[RNScreens] StackContainer [%ld] MODEL BEGIN", self.view.tag);
  for (UIViewController *viewController in self.viewControllers) {
    if (viewController == _emptyStackController) {
      continue;
    }
    RNSLogD(@"[RNScreens] %@", static_cast<RNSStackScreenController *>(viewController).configProvider.screenKey);
  }
#endif // RNS_DEBUG_LOGGING
}

@end
