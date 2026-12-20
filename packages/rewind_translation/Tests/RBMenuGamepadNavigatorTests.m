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

@end
