#ifndef REWINDBOX_PAIRING_FFI_H
#define REWINDBOX_PAIRING_FFI_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct RewindBoxRpPairSession RewindBoxRpPairSession;

typedef struct RewindBoxRpPairResult {
  int32_t status;         /* 0 = ok, 1 = cancelled, <0 = error */
  char *error_message;    /* UTF-8, NULL on success; freed by rewindbox_rppair_result_free */
  uint8_t *plist_bytes;   /* Raw RpPairingFile plist bytes on success; freed by rewindbox_rppair_result_free */
  size_t plist_len;
} RewindBoxRpPairResult;

typedef void (*RewindBoxRpPairReadyCallback)(
    const char *service_id,
    uint16_t port,
    const char *const *txt_keys,
    const char *const *txt_values,
    size_t txt_count,
    void *context);

typedef void (*RewindBoxRpPairPinCallback)(
    const char *pin,
    void *context);

const char *rewindbox_rppair_version_marker(void);
RewindBoxRpPairSession *rewindbox_rppair_session_new(void);
void rewindbox_rppair_session_cancel(RewindBoxRpPairSession *session);
void rewindbox_rppair_session_free(RewindBoxRpPairSession *session);
void rewindbox_rppair_result_free(RewindBoxRpPairResult *result);

/* Blocks the calling thread until pairing completes, fails, or is cancelled.
   Calls ready_cb after binding TCP socket so Swift can publish _remotepairing-pairable-host._tcp.
   Calls pin_cb once iOS initiates pairing and the 6-digit PIN is generated. */
RewindBoxRpPairResult rewindbox_rppair_session_run(
    RewindBoxRpPairSession *session,
    const char *host_name,
    const char *model,
    RewindBoxRpPairReadyCallback ready_cb,
    RewindBoxRpPairPinCallback pin_cb,
    void *context);

#ifdef __cplusplus
}
#endif
#endif
