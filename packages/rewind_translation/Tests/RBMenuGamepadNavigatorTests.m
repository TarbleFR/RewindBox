#import <UIKit/UIKit.h>
#import <XCTest/XCTest.h>
#import "../ios/Classes/Public/RewindTranslation.h"

@interface RBTestCustomSlider : UISlider
@property(nonatomic, assign) NSInteger incrementCount;
@property(nonatomic, assign) NSInteger decrementCount;
@end

@implementation RBTestCustomSlider
- (void)accessibilityIncrement {
    self.incrementCount += 1;
    self.value = MIN(self.maximumValue, self.value + 1.0f);
}
- (void)accessibilityDecrement {
    self.decrementCount += 1;
    self.value = MAX(self.minimumValue, self.value - 1.0f);
}
@end

@interface RBTestMenuTableController : UITableViewController
@property(nonatomic, strong) UISwitch *toggleSwitch;
@property(nonatomic, strong) UISlider *plainSlider;
@property(nonatomic, strong) RBTestCustomSlider *customSlider;
@property(nonatomic, strong) UISegmentedControl *headerSegment;
@property(nonatomic, assign) BOOL switchChangedFired;
@property(nonatomic, assign) BOOL plainSliderChangedFired;
@property(nonatomic, assign) BOOL headerSegmentChangedFired;
@property(nonatomic, strong, nullable) NSIndexPath *lastSelectedPath;
@property(nonatomic, copy, nullable) void (^onSelectRow)(NSIndexPath *path);
@end

@implementation RBTestMenuTableController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _toggleSwitch = [[UISwitch alloc] init];
        [_toggleSwitch addTarget:self action:@selector(handleSwitch:) forControlEvents:UIControlEventValueChanged];

        _plainSlider = [[UISlider alloc] init];
        _plainSlider.minimumValue = 0.0f;
        _plainSlider.maximumValue = 10.0f;
        _plainSlider.value = 5.0f;
        [_plainSlider addTarget:self action:@selector(handlePlainSlider:) forControlEvents:UIControlEventValueChanged];

        _customSlider = [[RBTestCustomSlider alloc] init];
        _customSlider.minimumValue = 0.0f;
        _customSlider.maximumValue = 10.0f;
        _customSlider.value = 3.0f;

        _headerSegment = [[UISegmentedControl alloc] initWithItems:@[@"All", @"Locked", @"Unlocked"]];
        _headerSegment.selectedSegmentIndex = 0;
        [_headerSegment addTarget:self action:@selector(handleSegment:) forControlEvents:UIControlEventValueChanged];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    _headerSegment.frame = CGRectMake(16, 8, 280, 32);
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 48)];
    [header addSubview:_headerSegment];
    self.tableView.tableHeaderView = header;
}

- (void)handleSwitch:(UISwitch *)sender {
    self.switchChangedFired = YES;
}

- (void)handlePlainSlider:(UISlider *)sender {
    self.plainSliderChangedFired = YES;
}

- (void)handleSegment:(UISegmentedControl *)sender {
    self.headerSegmentChangedFired = YES;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? 3 : 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    if (indexPath.section == 0 && indexPath.row == 0) {
        cell.textLabel.text = @"Graphics";
    } else if (indexPath.section == 0 && indexPath.row == 1) {
        cell.textLabel.text = @"VSync";
        cell.accessoryView = self.toggleSwitch;
    } else if (indexPath.section == 0 && indexPath.row == 2) {
        cell.textLabel.text = @"Sharpness";
        self.plainSlider.frame = CGRectMake(16, 8, 240, 30);
        [cell.contentView addSubview:self.plainSlider];
    } else {
        cell.textLabel.text = @"Custom Slider";
        self.customSlider.frame = CGRectMake(16, 8, 240, 30);
        [cell.contentView addSubview:self.customSlider];
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    self.lastSelectedPath = indexPath;
    if (self.onSelectRow) self.onSelectRow(indexPath);
}

@end

@interface RBTestTallSelfSizingMenuController : UITableViewController
@end

@implementation RBTestTallSelfSizingMenuController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 44.0;
    self.tableView.estimatedSectionFooterHeight = 20.0;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 6;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 5 ? 1 : 2;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 3 || section == 4) {
        return @"Explication multi-lignes volontairement plus haute que la hauteur estimée afin de reproduire le décalage UIKit lors d'un saut direct vers Quitter le jeu.";
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.text = (indexPath.section == 5)
        ? @"Quitter le jeu"
        : [NSString stringWithFormat:@"Option %ld-%ld", (long)indexPath.section, (long)indexPath.row];
    cell.detailTextLabel.text = (indexPath.section < 5) ? @"Sous-titre descriptif" : nil;
    return cell;
}

@end

@interface RBMenuGamepadNavigatorTests : XCTestCase
@end

@implementation RBMenuGamepadNavigatorTests

- (void)testTableNavigationControlsAndBackClose {
    RBTestMenuTableController *root = [[RBTestMenuTableController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:root];
    nav.view.frame = CGRectMake(0, 0, 390, 844);
    [nav.view layoutIfNeeded];
    [root.tableView reloadData];
    [root.tableView layoutIfNeeded];

    __block BOOL closed = NO;
    RBMenuGamepadNavigator *navigator = [RBMenuGamepadNavigator attachToMenuRoot:nav onRequestClose:^{
        closed = YES;
    }];

    // Confirm on row (0, 0) invokes tableView:didSelectRowAtIndexPath:
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionConfirm]);
    XCTAssertEqualObjects(root.lastSelectedPath, [NSIndexPath indexPathForRow:0 inSection:0]);

    // Down -> row (0, 1) with UISwitch: Confirm toggles switch & fires ValueChanged
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionDown]);
    XCTAssertEqualObjects(navigator.focusedIndexPath, [NSIndexPath indexPathForRow:1 inSection:0]);
    XCTAssertFalse(root.toggleSwitch.isOn);
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionConfirm]);
    XCTAssertTrue(root.toggleSwitch.isOn);
    XCTAssertTrue(root.switchChangedFired);

    // Left turns UISwitch off
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionLeft]);
    XCTAssertFalse(root.toggleSwitch.isOn);

    // Down -> row (0, 2) with plain UISlider: Right increments and fires ValueChanged
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionDown]);
    XCTAssertEqualObjects(navigator.focusedIndexPath, [NSIndexPath indexPathForRow:2 inSection:0]);
    const float beforePlain = root.plainSlider.value;
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionRight]);
    XCTAssertGreaterThan(root.plainSlider.value, beforePlain);
    XCTAssertTrue(root.plainSliderChangedFired);

    // Down -> row (1, 0) with custom slider overriding accessibilityIncrement
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionDown]);
    XCTAssertEqualObjects(navigator.focusedIndexPath, [NSIndexPath indexPathForRow:0 inSection:1]);
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionRight]);
    XCTAssertEqual(root.customSlider.incrementCount, 1);
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionLeft]);
    XCTAssertEqual(root.customSlider.decrementCount, 1);

    // R1 / L1 cycles header UISegmentedControl
    XCTAssertEqual(root.headerSegment.selectedSegmentIndex, 0);
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionPageNext]);
    XCTAssertEqual(root.headerSegment.selectedSegmentIndex, 1);
    XCTAssertTrue(root.headerSegmentChangedFired);
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionPagePrevious]);
    XCTAssertEqual(root.headerSegment.selectedSegmentIndex, 0);

    // Back on root invokes onRequestClose
    XCTAssertFalse(closed);
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionBack]);
    XCTAssertTrue(closed);

    [navigator detach];
}

- (void)testFocusRingUsesTableConvertedCoordinatesAndZeroZPosition {
    RBTestMenuTableController *root = [[RBTestMenuTableController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:root];
    nav.view.frame = CGRectMake(0, 0, 844, 390);
    [nav.view layoutIfNeeded];
    [root.tableView reloadData];
    [root.tableView layoutIfNeeded];

    RBMenuGamepadNavigator *navigator = [RBMenuGamepadNavigator attachToMenuRoot:nav onRequestClose:nil];
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionDown]);

    UIView *focusView = nil;
    for (UIView *sub in root.tableView.subviews) {
        if ([sub.accessibilityIdentifier isEqualToString:@"rewindbox.menu.gamepad.focus"]) {
            focusView = sub;
            break;
        }
    }
    if (focusView != nil) {
        XCTAssertEqualWithAccuracy(focusView.layer.zPosition, 0.0, 0.001);
        UITableViewCell *cell = [root.tableView cellForRowAtIndexPath:navigator.focusedIndexPath];
        if (cell != nil) {
            CGRect expected = CGRectInset([cell convertRect:cell.bounds toView:root.tableView], 0.5, 0.5);
            XCTAssertEqualWithAccuracy(focusView.frame.origin.x, expected.origin.x, 1.0);
            XCTAssertEqualWithAccuracy(focusView.frame.size.width, expected.size.width, 1.0);
        }
    }
    [navigator detach];
}

- (void)testActionSheetVisualOrderingAndHandlerInvocation {
    [RBMenuGamepadNavigator installAlertActionSupport];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Menu"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __block NSString *invoked = nil;
    // Cancel added FIRST (like MeloNX), must be placed LAST in visual navigation order.
    [sheet addAction:[UIAlertAction actionWithTitle:@"Resume"
                                              style:UIAlertActionStyleCancel
                                            handler:^(__unused UIAlertAction *a) { invoked = @"resume"; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Graphics"
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *a) { invoked = @"graphics"; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Quit"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(__unused UIAlertAction *a) { invoked = @"quit"; }]];

    RBMenuGamepadNavigator *navigator = [RBMenuGamepadNavigator attachToMenuRoot:sheet onRequestClose:nil];
    // Visual order: [0]=Graphics, [1]=Quit, [2]=Resume (cancel).
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionDown]);
    XCTAssertEqual(navigator.focusedAlertActionIndex, 1);
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionConfirm]);
    XCTAssertEqualObjects(invoked, @"quit");
    [navigator detach];

    // Back invokes cancel action handler.
    invoked = nil;
    RBMenuGamepadNavigator *navigator2 = [RBMenuGamepadNavigator attachToMenuRoot:sheet onRequestClose:nil];
    XCTAssertTrue([navigator2 performAction:RBMenuGamepadActionBack]);
    XCTAssertEqualObjects(invoked, @"resume");
    [navigator2 detach];
}

- (void)testInputCaptureSuspensionBlocksNavigation {
    RBTestMenuTableController *root = [[RBTestMenuTableController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:root];
    nav.view.frame = CGRectMake(0, 0, 390, 844);
    [root.tableView reloadData];

    RBMenuGamepadNavigator *navigator = [RBMenuGamepadNavigator attachToMenuRoot:nav onRequestClose:nil];
    [RBMenuGamepadNavigator beginInputCaptureSuspension];
    XCTAssertFalse([navigator performAction:RBMenuGamepadActionDown]);
    XCTAssertFalse([navigator performAction:RBMenuGamepadActionConfirm]);
    XCTAssertNil(root.lastSelectedPath);

    [RBMenuGamepadNavigator endInputCaptureSuspension];
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionConfirm]);
    XCTAssertEqualObjects(root.lastSelectedPath, [NSIndexPath indexPathForRow:0 inSection:0]);
    [navigator detach];
}

- (void)testWrapUpToLastRowInTallSelfSizingTableRevealsLastRow {
    RBTestTallSelfSizingMenuController *tall = [[RBTestTallSelfSizingMenuController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:tall];
    nav.view.frame = CGRectMake(0, 0, 844, 390);
    [nav.view layoutIfNeeded];
    [tall.tableView reloadData];
    [tall.tableView layoutIfNeeded];

    RBMenuGamepadNavigator *navigator = [RBMenuGamepadNavigator attachToMenuRoot:nav onRequestClose:nil];
    // Pressing Up from row (0, 0) wraps directly to the final "Quitter le jeu" row.
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionUp]);
    NSIndexPath *expectedLast = [NSIndexPath indexPathForRow:0 inSection:5];
    XCTAssertEqualObjects(navigator.focusedIndexPath, expectedLast);

    UITableViewCell *lastCell = [tall.tableView cellForRowAtIndexPath:expectedLast];
    XCTAssertNotNil(lastCell);
    CGRect rowRect = [tall.tableView rectForRowAtIndexPath:expectedLast];
    const CGFloat visibleBottom =
        tall.tableView.contentOffset.y + tall.tableView.bounds.size.height - tall.tableView.adjustedContentInset.bottom;
    XCTAssertLessThanOrEqual(CGRectGetMaxY(rowRect), visibleBottom + 1.0);

    // Wrapping Down from the last row returns to (0, 0) at the top.
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionDown]);
    XCTAssertEqualObjects(navigator.focusedIndexPath, [NSIndexPath indexPathForRow:0 inSection:0]);
    [navigator detach];
}

- (void)testHorizontalTwoButtonAlertHighlightsOnlySingleButton {
    [RBMenuGamepadNavigator installAlertActionSupport];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Quitter le jeu"
                                                                   message:@"Revenir à RewindBox ?"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Annuler" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Quitter le jeu" style:UIAlertActionStyleDestructive handler:nil]];

    // Build a deterministic 2-button side-by-side layout inside alert.view mirroring iOS 26.
    alert.view.frame = CGRectMake(0, 0, 300, 180);
    UIView *rowContainer = [[UIView alloc] initWithFrame:CGRectMake(12, 110, 276, 54)];
    UIView *leftButton = [[UIView alloc] initWithFrame:CGRectMake(0, 4, 132, 46)];
    UILabel *leftLabel = [[UILabel alloc] initWithFrame:CGRectMake(8, 12, 116, 22)];
    leftLabel.text = @"Annuler";
    [leftButton addSubview:leftLabel];

    UIView *rightButton = [[UIView alloc] initWithFrame:CGRectMake(144, 4, 132, 46)];
    UILabel *rightLabel = [[UILabel alloc] initWithFrame:CGRectMake(8, 12, 116, 22)];
    rightLabel.text = @"Quitter le jeu";
    [rightButton addSubview:rightLabel];

    [rowContainer addSubview:leftButton];
    [rowContainer addSubview:rightButton];
    [alert.view addSubview:rowContainer];

    RBMenuGamepadNavigator *navigator = [RBMenuGamepadNavigator attachToMenuRoot:alert onRequestClose:nil];
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionRight]);
    XCTAssertEqual(navigator.focusedAlertActionIndex, 1);

    UIView *focusView = nil;
    for (UIView *sub in alert.view.subviews) {
        if ([sub.accessibilityIdentifier isEqualToString:@"rewindbox.menu.gamepad.focus"]) {
            focusView = sub;
            break;
        }
    }
    if (focusView != nil) {
        // Must frame ONLY the right button (~132 pt wide), never the 276 pt shared row container.
        XCTAssertLessThan(focusView.frame.size.width, 160.0);
        XCTAssertGreaterThan(focusView.frame.origin.x, 120.0);
    }
    [navigator detach];
}

- (void)testAlertStripsMenuPressRecognizerWhenGamepadNavigatorIsActive {
    [RBMenuGamepadNavigator installAlertActionSupport];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Quitter le jeu"
                                                                   message:@"Revenir à RewindBox ?"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Annuler" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Quitter le jeu" style:UIAlertActionStyleDestructive handler:nil]];

    // Simulate UIKit's Menu-button cancel gesture recognizer attached to alert.view.
    UITapGestureRecognizer *menuPressGR = [[UITapGestureRecognizer alloc] init];
    menuPressGR.allowedTouchTypes = @[];
    menuPressGR.allowedPressTypes = @[@(UIPressTypeMenu)];
    [alert.view addGestureRecognizer:menuPressGR];

    RBMenuGamepadNavigator *navigator = [RBMenuGamepadNavigator attachToMenuRoot:alert onRequestClose:nil];
    XCTAssertFalse([menuPressGR.allowedPressTypes containsObject:@(UIPressTypeMenu)]);
    [navigator detach];
}

- (void)testScrollableActionSheetRevealsBottomCloseGameActionAcrossNestedScrollViews {
    [RBMenuGamepadNavigator installAlertActionSupport];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Hogwarts Legacy"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    NSArray<NSString *> *titles = @[
        @"Graphique RAM: Activé",
        @"État de la mémoire",
        @"Capture en direct: Désactivé",
        @"Priorité de l'émulation",
        @"Traduction automatique",
        @"Format d'écran",
        @"Modifier les commandes tactiles",
        @"Assignation de la manette",
        @"Masquer les commandes tactiles",
        @"Boutons des sticks (L3/R3)",
        @"Fermer le jeu",
    ];
    for (NSUInteger i = 0; i < titles.count; ++i) {
        UIAlertActionStyle style = (i == titles.count - 1) ? UIAlertActionStyleDestructive : UIAlertActionStyleDefault;
        [sheet addAction:[UIAlertAction actionWithTitle:titles[i] style:style handler:nil]];
    }

    // Mirror iOS 26 landscape popover ActionSheet: outer scrollable UIScrollView + inner non-scrolling UIScrollView.
    sheet.view.frame = CGRectMake(0, 0, 320, 260);
    UIScrollView *outerScroll = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 0, 320, 260)];
    outerScroll.contentSize = CGSizeMake(320, (CGFloat)titles.count * 52.0);
    UIScrollView *innerWrapper = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 0, 320, (CGFloat)titles.count * 52.0)];
    innerWrapper.contentSize = innerWrapper.bounds.size; // Non-overflowing inner scroll view (must NOT shadow outerScroll)
    for (NSUInteger i = 0; i < titles.count; ++i) {
        UIView *row = [[UIView alloc] initWithFrame:CGRectMake(8, (CGFloat)i * 52.0, 304, 48)];
        UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(12, 12, 280, 24)];
        lbl.text = titles[i];
        [row addSubview:lbl];
        [innerWrapper addSubview:row];
    }
    [outerScroll addSubview:innerWrapper];
    [sheet.view addSubview:outerScroll];

    RBMenuGamepadNavigator *navigator = [RBMenuGamepadNavigator attachToMenuRoot:sheet onRequestClose:nil];
    // Wrap Up from item 0 directly onto "Fermer le jeu" (index 10): outerScroll MUST scroll to reveal the bottom row.
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionUp]);
    XCTAssertEqual(navigator.focusedAlertActionIndex, (NSInteger)(titles.count - 1));
    const CGFloat bottomMaxY = (CGFloat)(titles.count - 1) * 52.0 + 48.0;
    XCTAssertGreaterThanOrEqual(outerScroll.contentOffset.y + outerScroll.bounds.size.height, bottomMaxY - 1.0);

    // Wrap Down from "Fermer le jeu" back to item 0: outerScroll MUST return to the top.
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionDown]);
    XCTAssertEqual(navigator.focusedAlertActionIndex, 0);
    XCTAssertLessThanOrEqual(outerScroll.contentOffset.y, 1.0);
    [navigator detach];
}

- (void)testNavigationControllerStripsMenuPressRecognizerToPreventModalSoftlock {
    RBTestMenuTableController *root = [[RBTestMenuTableController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:root];
    nav.view.frame = CGRectMake(0, 0, 390, 844);
    [nav.view layoutIfNeeded];

    UITapGestureRecognizer *menuPressGR = [[UITapGestureRecognizer alloc] init];
    menuPressGR.allowedTouchTypes = @[];
    menuPressGR.allowedPressTypes = @[@(UIPressTypeMenu)];
    [nav.view addGestureRecognizer:menuPressGR];

    RBMenuGamepadNavigator *navigator = [RBMenuGamepadNavigator attachToMenuRoot:nav onRequestClose:nil];
    XCTAssertFalse([menuPressGR.allowedPressTypes containsObject:@(UIPressTypeMenu)]);
    [navigator detach];
}

- (void)testAlertControllerSuppressesNativeFocusWhileGamepadActiveAndRestoresOnDetach {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Pause"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Reprendre" style:UIAlertActionStyleDefault handler:nil]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Fermer le jeu" style:UIAlertActionStyleDestructive handler:nil]];
    sheet.view.frame = CGRectMake(0, 0, 320, 260);
    UICollectionViewFlowLayout *layout = [[UICollectionViewFlowLayout alloc] init];
    UICollectionView *cv = [[UICollectionView alloc] initWithFrame:CGRectMake(0, 0, 320, 260)
                                              collectionViewLayout:layout];
    if (@available(iOS 15.0, *)) {
        cv.allowsFocus = YES;
    }
    [sheet.view addSubview:cv];

    RBMenuGamepadNavigator *navigator = [RBMenuGamepadNavigator attachToMenuRoot:sheet onRequestClose:nil];
    [navigator setValue:@YES forKey:@"controllerWasConnected"];
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionDown]);
    XCTAssertEqual(sheet.preferredFocusEnvironments.count, (NSUInteger)0);
    if (@available(iOS 15.0, *)) {
        XCTAssertFalse(cv.allowsFocus);
    }
    [navigator detach];
    if (@available(iOS 15.0, *)) {
        XCTAssertTrue(cv.allowsFocus);
    }
}

- (void)testNavigationControllerSuppressesNativeFocusOnlyWhenGamepadConnected {
    RBTestMenuTableController *root = [[RBTestMenuTableController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:root];
    nav.view.frame = CGRectMake(0, 0, 390, 844);
    [nav.view layoutIfNeeded];
    if (@available(iOS 15.0, *)) {
        root.tableView.allowsFocus = YES;
    }

    RBMenuGamepadNavigator *navigator = [RBMenuGamepadNavigator attachToMenuRoot:nav onRequestClose:nil];
    [navigator setValue:@NO forKey:@"controllerWasConnected"];
    if (@available(iOS 15.0, *)) {
        XCTAssertTrue(root.tableView.allowsFocus);
    }

    [navigator setValue:@YES forKey:@"controllerWasConnected"];
    XCTAssertTrue([navigator performAction:RBMenuGamepadActionDown]);
    XCTAssertEqual(nav.preferredFocusEnvironments.count, (NSUInteger)0);
    if (@available(iOS 15.0, *)) {
        XCTAssertFalse(root.tableView.allowsFocus);
    }
    [navigator detach];
    if (@available(iOS 15.0, *)) {
        XCTAssertTrue(root.tableView.allowsFocus);
    }
}

- (void)testAlertScrollRespectsFloatingHeaderOverlap {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Hogwarts Legacy"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    NSArray<NSString *> *titles = @[
        @"Action 0", @"Action 1", @"Action 2", @"Action 3", @"Action 4",
        @"Action 5", @"Action 6", @"Action 7", @"Action 8", @"Action 9",
    ];
    for (NSString *title in titles) {
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:nil]];
    }

    sheet.view.frame = CGRectMake(0, 0, 320, 260);
    UIScrollView *outerScroll = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 0, 320, 260)];
    outerScroll.contentSize = CGSizeMake(320, 600);
    for (NSUInteger i = 0; i < titles.count; ++i) {
        UIView *row = [[UIView alloc] initWithFrame:CGRectMake(8, (CGFloat)i * 56.0, 304, 48)];
        UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(12, 12, 280, 24)];
        lbl.text = titles[i];
        [row addSubview:lbl];
        [outerScroll addSubview:row];
    }
    [sheet.view addSubview:outerScroll];

    // Floating title label overlapping top 48 pt of outerScroll.
    UILabel *headerLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 320, 48)];
    headerLabel.text = @"Hogwarts Legacy";
    [sheet.view addSubview:headerLabel];

    RBMenuGamepadNavigator *navigator = [RBMenuGamepadNavigator attachToMenuRoot:sheet onRequestClose:nil];
    // Move down to row 8 so the list scrolls well past the top.
    for (NSInteger i = 0; i < 8; ++i) {
        XCTAssertTrue([navigator performAction:RBMenuGamepadActionDown]);
    }
    // Move back up to row 2 (y = 112..160) and verify it sits below the 48 pt floating header.
    for (NSInteger i = 0; i < 6; ++i) {
        XCTAssertTrue([navigator performAction:RBMenuGamepadActionUp]);
    }
    XCTAssertEqual(navigator.focusedAlertActionIndex, 2);
    const CGFloat row2TopInSheet = (2.0 * 56.0) - outerScroll.contentOffset.y;
    XCTAssertGreaterThanOrEqual(row2TopInSheet, 48.0);
    [navigator detach];
}

@end

@interface RBTestFakeButton : NSObject
@property(nonatomic, assign, getter=isPressed) BOOL pressed;
@property(nonatomic, assign) float value;
@end

@implementation RBTestFakeButton
@end

@interface RBTestFakeDpad : NSObject
@property(nonatomic, strong) RBTestFakeButton *up;
@property(nonatomic, strong) RBTestFakeButton *down;
@property(nonatomic, strong) RBTestFakeButton *left;
@property(nonatomic, strong) RBTestFakeButton *right;
@end

@implementation RBTestFakeDpad
- (instancetype)init {
    self = [super init];
    if (self) {
        _up = [RBTestFakeButton new];
        _down = [RBTestFakeButton new];
        _left = [RBTestFakeButton new];
        _right = [RBTestFakeButton new];
    }
    return self;
}
@end

@interface RBTestFakeExtendedPad : NSObject
@property(nonatomic, strong) RBTestFakeDpad *dpad;
@property(nonatomic, strong) RBTestFakeButton *buttonA;
@property(nonatomic, strong) RBTestFakeButton *buttonB;
@property(nonatomic, strong) RBTestFakeButton *buttonX;
@property(nonatomic, strong) RBTestFakeButton *buttonY;
@property(nonatomic, strong) RBTestFakeButton *leftShoulder;
@property(nonatomic, strong) RBTestFakeButton *rightShoulder;
@property(nonatomic, strong) RBTestFakeButton *leftTrigger;
@property(nonatomic, strong) RBTestFakeButton *rightTrigger;
@property(nonatomic, strong) RBTestFakeButton *leftThumbstickButton;
@property(nonatomic, strong) RBTestFakeButton *rightThumbstickButton;
@property(nonatomic, strong) RBTestFakeButton *buttonOptions;
@property(nonatomic, strong) RBTestFakeButton *buttonMenu;
@property(nonatomic, strong) RBTestFakeButton *buttonHome;
@end

@implementation RBTestFakeExtendedPad
- (instancetype)init {
    self = [super init];
    if (self) {
        _dpad = [RBTestFakeDpad new];
        _buttonA = [RBTestFakeButton new];
        _buttonB = [RBTestFakeButton new];
        _buttonX = [RBTestFakeButton new];
        _buttonY = [RBTestFakeButton new];
        _leftShoulder = [RBTestFakeButton new];
        _rightShoulder = [RBTestFakeButton new];
        _leftTrigger = [RBTestFakeButton new];
        _rightTrigger = [RBTestFakeButton new];
        _leftThumbstickButton = [RBTestFakeButton new];
        _rightThumbstickButton = [RBTestFakeButton new];
        _buttonOptions = [RBTestFakeButton new];
        _buttonMenu = [RBTestFakeButton new];
        _buttonHome = [RBTestFakeButton new];
    }
    return self;
}
@end

@interface RBMenuGamepadShortcutTests : XCTestCase
@end

@implementation RBMenuGamepadShortcutTests

- (void)tearDown {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults removeObjectForKey:@"flutter.in_game_menu_shortcut_v1"];
    [defaults removeObjectForKey:@"flutter.in_game_menu_shortcut_allow_home_v1"];
    RBMenuGamepadShortcutReload();
    [super tearDown];
}

- (void)testDefaultShortcutMatchesSelectStartAndHome {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults removeObjectForKey:@"flutter.in_game_menu_shortcut_v1"];
    [defaults removeObjectForKey:@"flutter.in_game_menu_shortcut_allow_home_v1"];
    RBMenuGamepadShortcutReload();

    XCTAssertEqualObjects(RBMenuGamepadShortcutSpec(), @"select+start");
    RBTestFakeExtendedPad *pad = [RBTestFakeExtendedPad new];
    XCTAssertFalse(RBMenuGamepadShortcutMatchesPad(pad));

    pad.buttonOptions.pressed = YES;
    XCTAssertFalse(RBMenuGamepadShortcutMatchesPad(pad));
    pad.buttonMenu.pressed = YES;
    XCTAssertTrue(RBMenuGamepadShortcutMatchesPad(pad));

    pad.buttonOptions.pressed = NO;
    pad.buttonMenu.pressed = NO;
    pad.buttonHome.pressed = YES;
    XCTAssertTrue(RBMenuGamepadShortcutMatchesPad(pad));
}

- (void)testCustomShortcutAndAllowHomeToggle {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setObject:@"l1+r1+start" forKey:@"flutter.in_game_menu_shortcut_v1"];
    [defaults setBool:NO forKey:@"flutter.in_game_menu_shortcut_allow_home_v1"];
    RBMenuGamepadShortcutReload();

    XCTAssertEqualObjects(RBMenuGamepadShortcutSpec(), @"start+l1+r1");
    RBTestFakeExtendedPad *pad = [RBTestFakeExtendedPad new];
    pad.buttonHome.pressed = YES;
    XCTAssertFalse(RBMenuGamepadShortcutMatchesPad(pad));

    pad.buttonHome.pressed = NO;
    pad.leftShoulder.pressed = YES;
    pad.rightShoulder.pressed = YES;
    XCTAssertFalse(RBMenuGamepadShortcutMatchesPad(pad));
    pad.buttonMenu.pressed = YES;
    XCTAssertTrue(RBMenuGamepadShortcutMatchesPad(pad));
}

- (void)testTriggerAnalogThresholdAndInvalidFallback {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setObject:@"l2+r2+start" forKey:@"flutter.in_game_menu_shortcut_v1"];
    [defaults setBool:NO forKey:@"flutter.in_game_menu_shortcut_allow_home_v1"];
    RBMenuGamepadShortcutReload();

    RBTestFakeExtendedPad *pad = [RBTestFakeExtendedPad new];
    pad.leftTrigger.value = 0.8f;
    pad.rightTrigger.value = 0.8f;
    pad.buttonMenu.pressed = YES;
    XCTAssertTrue(RBMenuGamepadShortcutMatchesPad(pad));

    // Single non-home button must fall back to select+start for safety.
    [defaults setObject:@"a" forKey:@"flutter.in_game_menu_shortcut_v1"];
    RBMenuGamepadShortcutReload();
    XCTAssertEqualObjects(RBMenuGamepadShortcutSpec(), @"select+start");
}

@end
