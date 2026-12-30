#ifndef RELOC_DEVICE_BRIDGE_H
#define RELOC_DEVICE_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*RLDevicePairingEvent)(const char *event_json, void *context);

/// Validates raw pairing plist bytes (supports both iOS 17-27 Remote Pairing `.rppairing`
/// and traditional Lockdown `.mobiledevicepairing` / `.plist`).
/// Returns JSON: {"ok":true,"kind":"remote_pairing"|"lockdown","identifier":"...","udid":"..."}
/// or {"ok":false,"error":"..."}. Caller frees returned string with rl_string_free().
char *rl_pairing_validate(const uint8_t *record, size_t length);

/// Starts iOS 27+ on-device Remote Pairing responder. Emits ready/connected/pin/completed/failed/cancelled JSON events.
uint64_t rl_device_pairing_start(const char *request_json, RLDevicePairingEvent callback, void *context);

/// Cancels an active on-device pairing session.
void rl_device_pairing_cancel(uint64_t handle);

/// Checks if a Bonjour _remotepairing._tcp announcement matches the stored pairing record's alt_irk.
bool rl_device_pairing_matches(const uint8_t *record, size_t length, const char *identifier, const char *auth_tag);

/// Verifies Remote Pairing or Lockdown connectivity over host_ip:port, establishes tunnel + RSD handshake,
/// and returns JSON including available carkit and dtservicehub capabilities.
/// Caller frees returned string with rl_string_free().
char *rl_device_pairing_verify(const uint8_t *record, size_t length, const char *host_ip, uint16_t port);

/// Opens an RSD/Lockdown service stream (e.g. com.apple.carkit.service) over a Remote Pairing or Lockdown tunnel
/// and bridges it to a local POSIX socket fd compatible with RLStreamSocket.
/// Returns JSON: {"ok":true,"handle":123,"fd":45,"service":"..."} or {"ok":false,"error":"..."}.
/// Caller owns the returned fd and must call rl_rppairing_close_service(handle) when done.
char *rl_rppairing_open_service(const uint8_t *record,
                                size_t length,
                                const char *host_ip,
                                uint16_t port,
                                const char *preferred_service);

/// Stops the background tunnel & stream pump for an opened Remote Pairing / Lockdown service handle.
void rl_rppairing_close_service(uint64_t handle);

/// Opens a persistent Apple Developer Mode LocationSimulation session over RSD (iOS 17-27.4+)
/// or legacy Lockdown `com.apple.dt.simulatelocation`, automatically mounting the Personalized DDI
/// if `com.apple.instruments.dtservicehub` is not yet mounted and DDI file paths are provided.
/// If DDI is unmounted and paths are NULL/empty, returns {"ok":false,"ddi_required":true,"error":"..."}.
/// On success, injects (initial_lat, initial_lon) immediately and returns {"ok":true,"handle":123,"ddi_mounted":bool}.
/// Caller frees returned string with rl_string_free() and closes with rl_devsim_close(handle).
char *rl_devsim_open(const uint8_t *record,
                     size_t length,
                     const char *host_ip,
                     uint16_t port,
                     double initial_lat,
                     double initial_lon,
                     const char *ddi_image_path,
                     const char *ddi_trustcache_path,
                     const char *ddi_manifest_path);

/// Updates the simulated GPS coordinate on an open Developer LocationSimulation handle.
/// Returns JSON: {"ok":true} or {"ok":false,"error":"..."}. Caller frees returned string with rl_string_free().
char *rl_devsim_set(uint64_t handle, double latitude, double longitude);

/// Sends stopLocationSimulation / clear and tears down the Developer LocationSimulation tunnel cleanly.
void rl_devsim_close(uint64_t handle);

/// Frees a C string allocated by this bridge.
void rl_string_free(char *value);

#ifdef __cplusplus
}
#endif

#endif
