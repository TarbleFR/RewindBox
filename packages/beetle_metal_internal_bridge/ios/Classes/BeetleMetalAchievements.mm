// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Native PlayStation 1 RetroAchievements client (rcheevos v12.5.0) for
// BeetleMetalCore.framework. Evaluates PlayStation MainRAM (0x000000..0x1FFFFF)
// through NeoBeetleMetalAPI::get_main_ram() on a private serial queue and
// synchronously drains before unload_game() so freed RAM is never accessed.

#import "BeetleMetalAchievements.h"
#import "BeetleMetalLocalization.h"

#import <achievement_translation/RBAchievementTranslation.h>
#import <retro_achievements_session/RBRASession.h>

#include <atomic>
#include <cstring>
#include <mutex>

#include "rc_api_request.h"
#include "rc_client.h"
#include "rc_consoles.h"
#include "rc_error.h"
#include "rc_hash.h"

static void* const kBeetleMetalRAQueueKey = (void*)&kBeetleMetalRAQueueKey;

static NSString* BMRAString(const char* text) {
    if (text == NULL) return @"";
    return [NSString stringWithUTF8String:text] ?: @"";
}

static BOOL BMRAIsValidMd5Hex(NSString* hash) {
    if (![hash isKindOfClass:NSString.class] || hash.length != 32) return NO;
    const char* s = hash.UTF8String;
    if (s == NULL) return NO;
    for (int i = 0; i < 32; ++i) {
        const char c = s[i];
        const BOOL hex = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
        if (!hex) return NO;
    }
    return YES;
}

@interface BeetleMetalAchievements ()
- (void)beginIdentifyOnQueue;
- (void)tickOnQueue;
- (void)refreshSummaryLocked;
- (void)publishState;
- (void)failWithCode:(NSString*)code;
- (void)note:(NSString*)event detail:(NSString*)detail;
@end

@implementation BeetleMetalAchievements {
    NSDictionary* _configuration;
    const NeoBeetleMetalAPI* _api;
    NeoBeetleMetalInstance* _instance;
    NSString* _romPath;
    NSString* _preHashHint;
    dispatch_queue_t _queue;
    dispatch_source_t _tickTimer;
    std::mutex _clientMutex;
    rc_client_t* _client;
    NSLock* _responseLock;
    NSURLSession* _urlSession;
    NSString* _userAgent;
    NSString* _errorCode;
    BOOL _started;
    BOOL _loadStarted;
    uint32_t _idleDivider;
    std::atomic<bool> _shutdown;
    std::atomic<bool> _failed;
    std::atomic<bool> _paused;
    std::atomic<bool> _loggedIn;
    std::atomic<bool> _gameReady;
    std::atomic<bool> _evaluated;
    std::atomic<bool> _active;
    std::atomic<bool> _hardcoreActive;
    std::atomic<bool> _restrictions;
    std::atomic<uint64_t> _generation;
    std::atomic<unsigned> _total;
    std::atomic<unsigned> _unlockedCount;
    std::atomic<unsigned> _gameId;
    std::atomic<uint64_t> _framesProcessed;
}

#pragma mark - rcheevos C Callbacks

static uint32_t BMRAReadMemory(uint32_t address, uint8_t* buffer, uint32_t count, rc_client_t* client) {
    BeetleMetalAchievements* ra = (__bridge BeetleMetalAchievements*)rc_client_get_userdata(client);
    if (ra == nil || buffer == NULL || count == 0 || ra->_shutdown.load() ||
        ra->_api == NULL || ra->_instance == NULL || ra->_api->get_main_ram == NULL) {
        if (buffer != NULL && count > 0) std::memset(buffer, 0, count);
        return 0;
    }
    size_t ramSize = 0;
    const uint8_t* ram = static_cast<const uint8_t*>(ra->_api->get_main_ram(ra->_instance, &ramSize));
    if (ram == NULL || ramSize == 0) {
        std::memset(buffer, 0, count);
        return 0;
    }
    // PS1 rcheevos address map: 0x000000..0x1FFFFF = 2 MiB MainRAM (Kernel + System RAM).
    if (address >= ramSize) {
        std::memset(buffer, 0, count);
        return 0;
    }
    const size_t avail = ramSize - address;
    const uint32_t copyLen = (count <= avail) ? count : static_cast<uint32_t>(avail);
    std::memcpy(buffer, ram + address, copyLen);
    if (copyLen < count) {
        std::memset(buffer + copyLen, 0, count - copyLen);
    }
    return copyLen;
}

static void BMRAServerCall(const rc_api_request_t* request,
                           rc_client_server_callback_t callback,
                           void* callbackData,
                           rc_client_t* client) {
    BeetleMetalAchievements* ra = (__bridge BeetleMetalAchievements*)rc_client_get_userdata(client);
    NSURL* url = (request && request->url != NULL) ? [NSURL URLWithString:BMRAString(request->url)] : nil;
    if (ra == nil || url == nil) {
        rc_api_server_response_t failure = {NULL, 0, RC_API_SERVER_RESPONSE_CLIENT_ERROR};
        callback(&failure, callbackData);
        return;
    }
    const uint64_t generation = ra->_generation.load();
    NSMutableURLRequest* urlRequest = [NSMutableURLRequest requestWithURL:url];
    [urlRequest setValue:ra->_userAgent forHTTPHeaderField:@"User-Agent"];
    if (request->post_data != NULL) {
        urlRequest.HTTPMethod = @"POST";
        urlRequest.HTTPBody = [NSData dataWithBytes:request->post_data length:std::strlen(request->post_data)];
        NSString* type = request->content_type != NULL ? BMRAString(request->content_type)
                                                       : @"application/x-www-form-urlencoded";
        [urlRequest setValue:type forHTTPHeaderField:@"Content-Type"];
    }
    [ra->_responseLock lock];
    NSURLSession* session = ra->_shutdown.load() ? nil : ra->_urlSession;
    if (session == nil) {
        [ra->_responseLock unlock];
        rc_api_server_response_t failure = {NULL, 0, RC_API_SERVER_RESPONSE_CLIENT_ERROR};
        callback(&failure, callbackData);
        return;
    }
    NSURLSessionDataTask* task =
        [session dataTaskWithRequest:urlRequest
                   completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
            NSData* body = [data copy];
            const NSInteger status =
                (error != nil) ? RC_API_SERVER_RESPONSE_RETRYABLE_CLIENT_ERROR
                : ([response isKindOfClass:NSHTTPURLResponse.class]
                       ? ((NSHTTPURLResponse*)response).statusCode
                       : RC_API_SERVER_RESPONSE_CLIENT_ERROR);
            dispatch_async(ra->_queue, ^{
                if (ra->_shutdown.load() || generation != ra->_generation.load()) return;
                std::lock_guard<std::mutex> lock(ra->_clientMutex);
                if (ra->_client == NULL) return;
                rc_api_server_response_t resp = {
                    (const char*)body.bytes, body.length, (int)status
                };
                callback(&resp, callbackData);
            });
        }];
    [task resume];
    [ra->_responseLock unlock];
}

static void BMRAEventHandler(const rc_client_event_t* event, rc_client_t* client) {
    BeetleMetalAchievements* ra = (__bridge BeetleMetalAchievements*)rc_client_get_userdata(client);
    if (ra == nil || event == NULL || ra->_shutdown.load()) return;
    const uint64_t generation = ra->_generation.load();
    switch (event->type) {
        case RC_CLIENT_EVENT_ACHIEVEMENT_TRIGGERED: {
            if (event->achievement == NULL) return;
            const NSUInteger achievementID = event->achievement->id;
            NSString* title = BMRAString(event->achievement->title);
            NSString* description = BMRAString(event->achievement->description);
            const NSUInteger points = event->achievement->points;
            dispatch_async(ra->_queue, ^{
                if (ra->_shutdown.load() || generation != ra->_generation.load()) return;
                {
                    std::lock_guard<std::mutex> lock(ra->_clientMutex);
                    if (ra->_client != NULL) [ra refreshSummaryLocked];
                }
                [ra note:@"ra.unlock"
                  detail:[NSString stringWithFormat:@"id=%lu unlocked=%u total=%u",
                          (unsigned long)achievementID, ra->_unlockedCount.load(), ra->_total.load()]];
                [ra publishState];
            });
            if (![ra->_configuration[@"notifications"] boolValue]) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (ra->_shutdown.load() || generation != ra->_generation.load()) return;
                if (ra.unlocked != nil) ra.unlocked(achievementID, title, description, points);
            });
            return;
        }
        case RC_CLIENT_EVENT_ACHIEVEMENT_PROGRESS_INDICATOR_SHOW:
        case RC_CLIENT_EVENT_ACHIEVEMENT_PROGRESS_INDICATOR_UPDATE: {
            if (event->achievement == NULL) return;
            if (![ra->_configuration[@"notifications"] boolValue]) return;
            NSString* measured = event->achievement->measured_progress[0] != '\0'
                ? BMRAString(event->achievement->measured_progress)
                : (event->achievement->measured_percent > 0.0f
                   ? [NSString stringWithFormat:@"%.0f%%", event->achievement->measured_percent] : @"");
            if (measured.length == 0) return;
            const NSUInteger achievementID = event->achievement->id;
            NSString* title = BMRAString(event->achievement->title);
            NSString* description = BMRAString(event->achievement->description);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (ra->_shutdown.load() || generation != ra->_generation.load()) return;
                if (ra.progress != nil) ra.progress(achievementID, title, description, measured);
            });
            return;
        }
        case RC_CLIENT_EVENT_ACHIEVEMENT_CHALLENGE_INDICATOR_SHOW:
        case RC_CLIENT_EVENT_ACHIEVEMENT_CHALLENGE_INDICATOR_HIDE: {
            if (event->achievement == NULL) return;
            const BOOL active = (event->type == RC_CLIENT_EVENT_ACHIEVEMENT_CHALLENGE_INDICATOR_SHOW);
            if (active && ![ra->_configuration[@"notifications"] boolValue]) return;
            const NSUInteger achievementID = event->achievement->id;
            NSString* title = active ? BMRAString(event->achievement->title) : @"";
            NSString* description = active ? BMRAString(event->achievement->description) : @"";
            dispatch_async(dispatch_get_main_queue(), ^{
                if (ra->_shutdown.load() || generation != ra->_generation.load()) return;
                if (ra.challenge != nil) ra.challenge(achievementID, active, title, description);
            });
            return;
        }
        case RC_CLIENT_EVENT_SERVER_ERROR:
        case RC_CLIENT_EVENT_DISCONNECTED:
        case RC_CLIENT_EVENT_RECONNECTED: {
            NSString* code = (event->type == RC_CLIENT_EVENT_SERVER_ERROR) ? @"RA_SERVER_ERROR"
                           : (event->type == RC_CLIENT_EVENT_DISCONNECTED) ? @"RA_SYNC_PENDING" : @"";
            dispatch_async(ra->_queue, ^{
                if (ra->_shutdown.load() || generation != ra->_generation.load() || ra->_failed.load()) return;
                ra->_errorCode = code;
                [ra publishState];
            });
            return;
        }
        case RC_CLIENT_EVENT_RESET: {
            dispatch_async(ra->_queue, ^{
                if (ra->_shutdown.load() || generation != ra->_generation.load()) return;
                [ra failWithCode:@"RA_HARDCORE_RESET_REQUIRED"];
            });
            return;
        }
        default:
            return;
    }
}

static void BMRAGameLoaded(int result, const char* message, rc_client_t* client, void* userdata) {
    (void)message;
    BeetleMetalAchievements* ra = (__bridge BeetleMetalAchievements*)rc_client_get_userdata(client);
    if (ra == nil || ra->_shutdown.load() || ra->_failed.load() ||
        (uint64_t)(uintptr_t)userdata != ra->_generation.load()) {
        return;
    }
    ra->_loadStarted = NO;
    if (result != RC_OK) {
        NSString* detail = [NSString stringWithFormat:@"load_failed result=%d", result];
        if (result == RC_NO_GAME_LOADED) {
            const rc_client_game_t* unknown = rc_client_get_game_info(client);
            const char* md5 = unknown != NULL ? unknown->hash : NULL;
            if (md5 != NULL && std::strlen(md5) == 32) {
                detail = [detail stringByAppendingFormat:@" unknown_hash=%s", md5];
            }
        }
        [ra note:@"ra.game" detail:detail];
        NSString* code = (result == RC_NO_GAME_LOADED) ? @"RA_GAME_NOT_RECOGNIZED"
                       : (result == RC_INVALID_STATE) ? @"RA_GAME_HASH_FAILED"
                       : (result == RC_NO_RESPONSE) ? @"RA_NETWORK_UNAVAILABLE"
                       : @"RA_GAME_LOAD_FAILED";
        [ra failWithCode:code];
        return;
    }
    const rc_client_game_t* game = rc_client_get_game_info(client);
    if (game == NULL || game->id == 0 || !rc_client_is_game_loaded(client)) {
        [ra failWithCode:@"RA_GAME_NOT_RECOGNIZED"];
        return;
    }
    ra->_gameId.store(game->id);
    ra->_gameReady.store(true);
    ra->_evaluated.store(false);
    ra->_errorCode = @"";
    [ra refreshSummaryLocked];
    [ra note:@"ra.game"
      detail:[NSString stringWithFormat:@"loaded id=%u achievements=%u hardcore=%d",
              game->id, ra->_total.load(), rc_client_get_hardcore_enabled(client)]];

    rc_client_achievement_list_t* list = rc_client_create_achievement_list(
        client, RC_CLIENT_ACHIEVEMENT_CATEGORY_CORE_AND_UNOFFICIAL,
        RC_CLIENT_ACHIEVEMENT_LIST_GROUPING_LOCK_STATE);
    NSMutableArray* sources = [NSMutableArray array];
    if (list != NULL) {
        for (uint32_t b = 0; b < list->num_buckets; ++b) {
            const rc_client_achievement_bucket_t* bucket = &list->buckets[b];
            for (uint32_t i = 0; i < bucket->num_achievements; ++i) {
                const rc_client_achievement_t* item = bucket->achievements[i];
                if (item == NULL) continue;
                [sources addObject:@{
                    @"id" : @(item->id),
                    @"title" : BMRAString(item->title),
                    @"description" : BMRAString(item->description),
                }];
            }
        }
        rc_client_destroy_achievement_list(list);
    }
    if (sources.count > 0) {
        RBAchievementPrefetch(sources);
    }
    [ra publishState];
}

static void BMRATokenLogin(int result, const char* message, rc_client_t* client, void* userdata) {
    (void)message;
    BeetleMetalAchievements* ra = (__bridge BeetleMetalAchievements*)rc_client_get_userdata(client);
    if (ra == nil || ra->_shutdown.load() || ra->_failed.load() ||
        (uint64_t)(uintptr_t)userdata != ra->_generation.load()) {
        return;
    }
    if (result == RC_OK && rc_client_get_user_info(client) != NULL) {
        ra->_loggedIn.store(true);
        [ra note:@"ra.login" detail:@"result=0"];
        [ra publishState];
        dispatch_async(ra->_queue, ^{ [ra beginIdentifyOnQueue]; });
        return;
    }
    [ra note:@"ra.login" detail:[NSString stringWithFormat:@"result=%d", result]];
    const bool refused = (result == RC_INVALID_CREDENTIALS ||
                          result == RC_EXPIRED_TOKEN ||
                          result == RC_ACCESS_DENIED);
    const bool unreachable = (result == RC_NO_RESPONSE || result == RC_INVALID_JSON);
    [ra failWithCode:refused ? @"RA_AUTHENTICATION_FAILED"
                   : unreachable ? @"RA_NETWORK_UNAVAILABLE"
                   : @"RA_LOGIN_FAILED"];
}

#pragma mark - Lifecycle

- (instancetype)initWithConfiguration:(NSDictionary*)configuration
                                  api:(const NeoBeetleMetalAPI*)api
                             instance:(NeoBeetleMetalInstance*)instance
                              romPath:(NSString*)romPath
                          preHashHint:(NSString*)preHashHint {
    self = [super init];
    if (self) {
        _configuration = [configuration isKindOfClass:NSDictionary.class] ? configuration : @{};
        _api = api;
        _instance = instance;
        _romPath = [romPath copy] ?: @"";
        _preHashHint = BMRAIsValidMd5Hex(preHashHint) ? [preHashHint.lowercaseString copy] : nil;
        _errorCode = @"";
        _responseLock = [NSLock new];
        _queue = dispatch_queue_create("com.rewindbox.beetlemetal.retroachievements", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(_queue, kBeetleMetalRAQueueKey, kBeetleMetalRAQueueKey, NULL);
        NSNumber* gen = [_configuration[@"generation"] isKindOfClass:NSNumber.class]
                            ? _configuration[@"generation"]
                            : nil;
        _generation.store(gen.unsignedLongLongValue);
    }
    return self;
}

- (void)dealloc {
    [self shutdown];
}

- (BOOL)hardcoreRestrictionsActive {
    return _restrictions.load() && !_failed.load() && !_shutdown.load();
}

- (BOOL)active {
    return _active.load();
}

- (BOOL)gameLoaded {
    return _gameReady.load();
}

- (BOOL)hardcoreActive {
    return _hardcoreActive.load();
}

- (NSUInteger)totalCount {
    return _total.load();
}

- (NSUInteger)unlockedCount {
    return _unlockedCount.load();
}

- (NSUInteger)gameId {
    return _gameId.load();
}

- (NSString*)statusSummary {
    NSString* lang = [_configuration[@"language"] isKindOfClass:NSString.class]
                         ? (NSString*)_configuration[@"language"]
                         : @"en";
    if (![_configuration[@"enabled"] boolValue]) return BeetleMetalLocalized(lang, @"Désactivé", @"Disabled");
    if (_active.load() || (_gameReady.load() && _total.load() > 0)) {
        const bool hc = _hardcoreActive.load() || (!_evaluated.load() && _restrictions.load());
        return [NSString stringWithFormat:@"%u/%u%@",
                _unlockedCount.load(), _total.load(),
                hc ? @" (Hardcore)" : @""];
    }
    if (_failed.load()) {
        if ([_errorCode isEqualToString:@"RA_GAME_NOT_RECOGNIZED"]) {
            return BeetleMetalLocalized(lang, @"Jeu non reconnu", @"Game not recognized");
        }
        if ([_errorCode isEqualToString:@"RA_NO_ACHIEVEMENTS"]) {
            return BeetleMetalLocalized(lang, @"Aucun succès", @"No achievements");
        }
        if ([_errorCode isEqualToString:@"RA_NETWORK_UNAVAILABLE"]) {
            return BeetleMetalLocalized(lang, @"Hors ligne", @"Offline");
        }
        return BeetleMetalLocalized(lang, @"Inactif", @"Inactive");
    }
    if (_loggedIn.load()) return BeetleMetalLocalized(lang, @"Identification…", @"Identifying…");
    return BeetleMetalLocalized(lang, @"Connexion…", @"Connecting…");
}

- (void)note:(NSString*)event detail:(NSString*)detail {
    void (^journal)(NSString*, NSString*) = self.journal;
    if (journal != nil) journal(event, detail ?: @"");
}

- (void)publishState {
    if (_shutdown.load()) return;
    RBRAPublishSessionState(_configuration, @{
        @"active" : @(_active.load()),
        @"loggedIn" : @(_loggedIn.load()),
        @"gameLoaded" : @(_gameReady.load()),
        @"hardcoreActive" : @(_hardcoreActive.load()),
        @"totalCount" : @(_total.load()),
        @"unlockedCount" : @(_unlockedCount.load()),
        @"gameId" : @(_gameReady.load() ? _gameId.load() : 0u),
        @"errorCode" : _errorCode ?: @"",
    });
}

- (void)failWithCode:(NSString*)code {
    _failed.store(true);
    _active.store(false);
    _errorCode = [code copy] ?: @"";
    _gameReady.store(false);
    _hardcoreActive.store(false);
    _restrictions.store(false);
    [self note:@"ra.failed" detail:_errorCode];
    [self publishState];
}

- (void)refreshSummaryLocked {
    if (_client == NULL) return;
    rc_client_user_game_summary_t summary{};
    rc_client_get_user_game_summary(_client, &summary);
    _total.store(summary.num_core_achievements);
    _unlockedCount.store(summary.num_unlocked_achievements);
    const bool evaluated = _evaluated.load();
    const bool isActive = evaluated && _gameReady.load() &&
                          summary.num_core_achievements > summary.num_unsupported_achievements;
    _active.store(isActive);
    _hardcoreActive.store(isActive && rc_client_get_hardcore_enabled(_client));
    if (evaluated && summary.num_core_achievements == 0) {
        _errorCode = @"RA_NO_ACHIEVEMENTS";
    } else if (evaluated && summary.num_core_achievements <= summary.num_unsupported_achievements) {
        _errorCode = @"RA_ACHIEVEMENTS_UNSUPPORTED";
    }
    if (evaluated && !isActive) {
        _failed.store(true);
        _restrictions.store(false);
    }
}

- (void)startWithCheatsEnabled:(BOOL)cheatsEnabled {
    dispatch_async(_queue, ^{
        if (self->_started || self->_shutdown.load()) return;
        self->_started = YES;
        NSString* sessionID = [self->_configuration[@"sessionId"] isKindOfClass:NSString.class]
                                  ? self->_configuration[@"sessionId"]
                                  : nil;
        if (![self->_configuration[@"enabled"] boolValue] || sessionID.length == 0) {
            return;
        }
        if (![self->_configuration[@"supported"] boolValue]) {
            [self failWithCode:@"RA_UNSUPPORTED"];
            return;
        }
        if (self->_api == NULL || self->_instance == NULL || self->_api->get_main_ram == NULL) {
            [self failWithCode:@"RA_CORE_UNSUPPORTED"];
            return;
        }
        NSString* username = [self->_configuration[@"username"] isKindOfClass:NSString.class]
                                 ? self->_configuration[@"username"]
                                 : nil;
        NSString* token = [self->_configuration[@"token"] isKindOfClass:NSString.class]
                              ? self->_configuration[@"token"]
                              : nil;
        if (username.length == 0 || token.length == 0) {
            [self failWithCode:@"RA_CREDENTIALS_MISSING"];
            return;
        }

        const BOOL requestedHardcore = [self->_configuration[@"hardcore"] boolValue];
        const BOOL applyHardcore = requestedHardcore && !cheatsEnabled;
        self->_restrictions.store(applyHardcore);

        static dispatch_once_t cdreaderOnce;
        dispatch_once(&cdreaderOnce, ^{ rc_hash_init_default_cdreader(); });

        rc_client_t* client = rc_client_create(BMRAReadMemory, BMRAServerCall);
        if (client == NULL) {
            [self failWithCode:@"RA_CLIENT_UNAVAILABLE"];
            return;
        }
        rc_client_set_userdata(client, (__bridge void*)self);
        rc_client_set_event_handler(client, BMRAEventHandler);
        rc_client_set_allow_background_memory_reads(client, 0);
        rc_client_set_hardcore_enabled(client, applyHardcore ? 1 : 0);

        char clause[128] = {0};
        rc_client_get_user_agent_clause(client, clause, sizeof(clause));
        NSString* version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"0";
        self->_userAgent = [NSString stringWithFormat:@"RewindBox/%@ %s", version, clause];

        NSURLSessionConfiguration* netCfg = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        netCfg.timeoutIntervalForRequest = 30;
        [self->_responseLock lock];
        self->_urlSession = [NSURLSession sessionWithConfiguration:netCfg];
        [self->_responseLock unlock];

        {
            std::lock_guard<std::mutex> lock(self->_clientMutex);
            self->_client = client;
        }

        // 60 Hz non-blocking evaluation timer on _queue
        self->_tickTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self->_queue);
        dispatch_source_set_timer(self->_tickTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, 16666667LL),
                                  16666667ULL,
                                  2000000ULL);
        __weak BeetleMetalAchievements* weakSelf = self;
        dispatch_source_set_event_handler(self->_tickTimer, ^{
            [weakSelf tickOnQueue];
        });
        dispatch_resume(self->_tickTimer);

        [self publishState];
        const uint64_t generation = self->_generation.load();
        std::lock_guard<std::mutex> lock(self->_clientMutex);
        rc_client_begin_login_with_token(self->_client, username.UTF8String, token.UTF8String,
                                         BMRATokenLogin, (void*)(uintptr_t)generation);
    });
}

- (void)beginIdentifyOnQueue {
    if (_shutdown.load() || _failed.load() || _loadStarted || _gameReady.load()) return;
    _loadStarted = YES;
    const uint64_t generation = _generation.load();
    std::lock_guard<std::mutex> lock(_clientMutex);
    if (_client == NULL) return;
    if (_preHashHint.length == 32) {
        [self note:@"ra.identify" detail:@"source=prehash"];
        rc_client_begin_load_game(_client, _preHashHint.UTF8String, BMRAGameLoaded,
                                  (void*)(uintptr_t)generation);
    } else if (_romPath.length > 0) {
        [self note:@"ra.identify" detail:@"source=file"];
        rc_client_begin_identify_and_load_game(_client, RC_CONSOLE_PLAYSTATION,
                                               _romPath.fileSystemRepresentation,
                                               NULL, 0, BMRAGameLoaded,
                                               (void*)(uintptr_t)generation);
    } else {
        [self failWithCode:@"RA_GAME_HASH_FAILED"];
    }
}

- (void)tickOnQueue {
    if (_shutdown.load() || _failed.load()) return;
    std::lock_guard<std::mutex> lock(_clientMutex);
    if (_client == NULL) return;

    if (!_paused.load() && _gameReady.load()) {
        rc_client_do_frame(_client);
        _framesProcessed.fetch_add(1);
        if (!_evaluated.exchange(true)) {
            [self refreshSummaryLocked];
            [self note:@"ra.active"
                detail:[NSString stringWithFormat:@"active=%d total=%u unlocked=%u hardcore=%d",
                        _active.load() ? 1 : 0, _total.load(), _unlockedCount.load(),
                        _hardcoreActive.load() ? 1 : 0]];
            [self publishState];
        }
    } else {
        if (++_idleDivider >= 60u) {
            _idleDivider = 0;
            rc_client_idle(_client);
        }
    }
}

- (void)setPaused:(BOOL)paused {
    _paused.store(paused != NO);
}

- (void)notifyReset {
    dispatch_async(_queue, ^{
        if (self->_shutdown.load() || self->_failed.load() || !self->_gameReady.load()) return;
        std::lock_guard<std::mutex> lock(self->_clientMutex);
        if (self->_client != NULL) {
            rc_client_reset(self->_client);
            [self refreshSummaryLocked];
        }
        [self publishState];
    });
}

- (NSArray<NSDictionary*>*)snapshotAchievementItems {
    if (_shutdown.load() || !_gameReady.load()) return @[];
    std::lock_guard<std::mutex> lock(_clientMutex);
    if (_client == NULL || _shutdown.load() || !_gameReady.load()) return @[];
    rc_client_achievement_list_t* list = rc_client_create_achievement_list(
        _client, RC_CLIENT_ACHIEVEMENT_CATEGORY_CORE_AND_UNOFFICIAL,
        RC_CLIENT_ACHIEVEMENT_LIST_GROUPING_PROGRESS);
    NSMutableArray<NSDictionary*>* items = [NSMutableArray array];
    if (list != NULL) {
        for (uint32_t b = 0; b < list->num_buckets; ++b) {
            const rc_client_achievement_bucket_t* bucket = &list->buckets[b];
            const BOOL bucketActiveChallenge =
                (bucket->bucket_type == RC_CLIENT_ACHIEVEMENT_BUCKET_ACTIVE_CHALLENGE);
            for (uint32_t i = 0; i < bucket->num_achievements; ++i) {
                const rc_client_achievement_t* item = bucket->achievements[i];
                if (item == NULL) continue;
                NSString* progress = item->measured_progress[0] != '\0'
                    ? BMRAString(item->measured_progress) : @"";
                const BOOL unlocked =
                    (item->unlocked != RC_CLIENT_ACHIEVEMENT_UNLOCKED_NONE ||
                     item->state == RC_CLIENT_ACHIEVEMENT_STATE_UNLOCKED);
                const BOOL activeChallenge = !unlocked &&
                    (bucketActiveChallenge || item->bucket == RC_CLIENT_ACHIEVEMENT_BUCKET_ACTIVE_CHALLENGE);
                [items addObject:@{
                    @"id": @(item->id),
                    @"title": BMRAString(item->title),
                    @"description": BMRAString(item->description),
                    @"points": @(item->points),
                    @"unlocked": @(unlocked),
                    @"activeChallenge": @(activeChallenge),
                    @"progress": progress,
                    @"progressPercent": @(item->measured_percent),
                    @"unofficial": @(item->category == RC_CLIENT_ACHIEVEMENT_CATEGORY_UNOFFICIAL),
                }];
            }
        }
        rc_client_destroy_achievement_list(list);
    }
    return items;
}

- (void)shutdown {
    if (_shutdown.exchange(true)) return;
    _generation.fetch_add(1);
    _restrictions.store(false);
    _gameReady.store(false);
    _loggedIn.store(false);
    _active.store(false);
    _hardcoreActive.store(false);

    [_responseLock lock];
    [_urlSession invalidateAndCancel];
    _urlSession = nil;
    [_responseLock unlock];

    // Drain _queue synchronously so no timer tick can read MainRAM after unload_game().
    dispatch_block_t teardown = ^{
        if (self->_tickTimer != nil) {
            dispatch_source_cancel(self->_tickTimer);
            self->_tickTimer = nil;
        }
        {
            std::lock_guard<std::mutex> lock(self->_clientMutex);
            if (self->_client != NULL) {
                rc_client_destroy(self->_client);
                self->_client = NULL;
            }
        }
        [self->_responseLock lock];
        [self->_urlSession invalidateAndCancel];
        self->_urlSession = nil;
        [self->_responseLock unlock];
    };

    if (dispatch_get_specific(kBeetleMetalRAQueueKey) == kBeetleMetalRAQueueKey) {
        teardown();
    } else if (_queue != nil) {
        dispatch_sync(_queue, teardown);
    }

    [self note:@"ra.session_end"
        detail:[NSString stringWithFormat:@"frames=%llu", (unsigned long long)_framesProcessed.load()]];
}

@end
