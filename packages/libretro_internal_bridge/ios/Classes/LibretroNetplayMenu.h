#import <UIKit/UIKit.h>

#import "LibretroNetplayEngine.h"
#import "LibretroSessionMenu.h"

NS_ASSUME_NONNULL_BEGIN

/// In-game Netplay multiplayer menu controller (create room, browse active
/// RetroArch Lobby + LAN rooms, join by invite code/IP, live room management,
/// chat, and in-game multiplayer button visibility toggle).
@interface LibretroNetplayMenu : NSObject

- (instancetype)initWithEngine:(LibretroNetplayEngine *)engine
                        coreId:(NSString *)coreId
                      coreName:(NSString *)coreName
                   coreVersion:(NSString *)coreVersion
                      gameName:(NSString *)gameName
                    contentCRC:(uint32_t)contentCRC
                          text:(NSString * (^)(NSString *key))text
             buttonHiddenState:(BOOL (^)(void))buttonHiddenState
               setButtonHidden:(void (^)(BOOL hidden))setButtonHidden
                    showStatus:(void (^)(NSString *message))showStatus;

/// Root Netplay page pushed from the in-game menu or presented directly from
/// the in-game Multiplayer HUD button.
- (LibretroMenuPage *)rootPage;

/// Rebuilds the currently displayed Netplay page when status, peers or chat
/// updates arrive asynchronously on the main thread.
- (void)refreshVisiblePage;

/// Formats a structured notice emitted by LibretroNetplayEngine using the
/// session's translated uiText catalog.
- (NSString *)formatEngineNotice:(NSString *)rawNotice;

@end

NS_ASSUME_NONNULL_END
