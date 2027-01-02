#ifndef IB_RPPAIRING_H
#define IB_RPPAIRING_H

#include <stddef.h>
#include <stdint.h>

typedef struct IbRpPairing IbRpPairing;
typedef void (*IbRpPinCallback)(const char *pin, void *context);

IbRpPairing *ib_rp_new(const char *name, char **error);
uint16_t ib_rp_port(const IbRpPairing *session);
const char *ib_rp_service_name(const IbRpPairing *session);
size_t ib_rp_txt_count(const IbRpPairing *session);
const char *ib_rp_txt_key(const IbRpPairing *session, size_t index);
const char *ib_rp_txt_value(const IbRpPairing *session, size_t index);
int32_t ib_rp_accept(const IbRpPairing *session,
                     IbRpPinCallback pin_callback, void *pin_context,
                     uint8_t **out_plist, size_t *out_len,
                     char **out_device_name, char **error);
void ib_rp_cancel(const IbRpPairing *session);
void ib_rp_free(IbRpPairing *session);
void ib_rp_bytes_free(uint8_t *bytes, size_t len);
void ib_rp_string_free(char *string);

/* Loopback VPN (WireGuard server on 127.0.0.1:51820) */
void ib_loopback_start(void);
void ib_loopback_stop(void);
int32_t ib_loopback_status(int64_t *out_seen_ms);
char *ib_loopback_config(void);

/* Device control over RPPairing -> TLS-PSK -> RSD */
int32_t ib_device_connect(const uint8_t *pairing, size_t pairing_len,
                          const char *device_ip, const char *host_name,
                          char **error);
void ib_device_disconnect(void);
int32_t ib_device_connected(void);
int32_t ib_device_info(char **out_json, char **error);
int32_t ib_device_list_apps(char **out_json, char **error);
int32_t ib_device_screenshot(uint8_t **out_data, size_t *out_len, char **error);
int32_t ib_device_power(const char *action, char **error);
int32_t ib_device_launch_app(const char *bundle_id, char **out_json, char **error);
int32_t ib_device_uninstall_app(const char *bundle_id, char **error);
int32_t ib_device_list_dir(const char *path, char **out_json, char **error);
int32_t ib_device_read_file(const char *path, uint8_t **out_data, size_t *out_len, char **error);
int32_t ib_device_write_file(const char *path, const uint8_t *data, size_t data_len, char **error);
int32_t ib_device_syslog(int32_t max_lines, int32_t timeout_ms, char **out_json, char **error);
int32_t ib_device_install_ipa(const char *ipa_path, char **error);
int32_t ib_device_tap(int32_t x, int32_t y, char **error);
int32_t ib_device_swipe(int32_t x1, int32_t y1, int32_t x2, int32_t y2,
                        int32_t steps, int32_t delay_ms, char **error);
int32_t ib_device_type_text(const char *text, char **error);
int32_t ib_device_clipboard_get(char **out_json, char **error);
int32_t ib_device_clipboard_set(const char *text, char **error);
int32_t ib_device_rotate(const char *direction, char **out_json, char **error);
int32_t ib_device_processes(char **out_json, char **error);
int32_t ib_device_kill_process(int32_t pid, char **error);
int32_t ib_device_set_location(double latitude, double longitude, char **error);
int32_t ib_device_clear_location(char **error);
int32_t ib_device_sysdiagnose(uint8_t **out_data, size_t *out_len,
                              char **out_name, char **error);
int32_t ib_device_backup(const char *backup_root, const char *udid, char **error);
int32_t ib_device_restore(const char *backup_root, const char *udid, char **error);
int32_t ib_device_button(const char *name, char **error);
int32_t ib_device_delete_path(const char *path, char **error);
int32_t ib_device_mkdir(const char *path, char **error);
int32_t ib_device_rename(const char *source, const char *target, char **error);
int32_t ib_device_developer_mode_status(char **out_json, char **error);
int32_t ib_device_lookup_developer_image(char **out_json, char **error);
int32_t ib_device_mount_developer_image(const uint8_t *image, size_t image_len,
                                        const uint8_t *signature, size_t signature_len,
                                        char **error);
int32_t ib_device_unmount_developer_image(char **error);
int32_t ib_device_diagnostics(const char *kind, char **out_json, char **error);
int32_t ib_device_app_icon(const char *bundle_id, uint8_t **out_data, size_t *out_len,
                           char **error);
int32_t ib_device_debug_connect(char **error);
int32_t ib_device_debug_send(const char *command, char **out_response, char **error);
void ib_device_debug_disconnect(void);
int32_t ib_device_jit_attach(int32_t pid, char **out_response, char **error);
typedef void (*IbProgressCallback)(void *context, uint32_t percent);
int32_t ib_device_install_ipa_progress(const char *ipa_path, IbProgressCallback callback,
                                       void *context, char **error);
int32_t ib_device_jit_launch(const char *bundle_id, char **out_json, char **error);
int32_t ib_device_enter_recovery(char **error);
int32_t ib_device_network_monitor(int32_t duration_ms, int32_t max_events,
                                  char **out_json, char **error);
typedef void (*IbFrameCallback)(void *context, const uint8_t *data, size_t len);
int32_t ib_device_display_start(IbFrameCallback callback, void *context, int32_t display_id,
                                char **out_json, char **error);
void ib_device_display_stop(void);
int32_t ib_device_display_active(void);
int32_t ib_device_system_monitor(int32_t duration_ms, int32_t max_samples,
                                 char **out_json, char **error);
int32_t ib_device_gpu_monitor(int32_t duration_ms, int32_t max_samples,
                              char **out_json, char **error);
int32_t ib_device_notifications(int32_t duration_ms, int32_t max_events,
                                char **out_json, char **error);
int32_t ib_device_post_notification(const char *name, char **error);
int32_t ib_device_oslog(int32_t pid, int32_t duration_ms, int32_t max_lines,
                        char **out_json, char **error);
int32_t ib_device_energy_monitor(char **out_json, char **error);
int32_t ib_device_dvt_info(char **out_json, char **error);
int32_t ib_device_config_get(char **out_json, char **error);
int32_t ib_device_config_set(const char *key, const char *value, char **error);
int32_t ib_device_wallpaper(const char *kind, uint8_t **out_data, size_t *out_len,
                            char **error);
int32_t ib_device_set_name(const char *name, char **error);
int32_t ib_device_crash_list(char **out_json, char **error);
int32_t ib_device_crash_read(const char *name, uint8_t **out_data, size_t *out_len, char **error);
int32_t ib_device_crash_delete(const char *name, char **error);
int32_t ib_device_profiles_list(char **out_json, char **error);
int32_t ib_device_profile_install(const uint8_t *data, size_t data_len, char **error);
int32_t ib_device_profile_remove(const char *uuid, char **error);
int32_t ib_device_container_list(const char *bundle_id, const char *path,
                                char **out_json, char **error);
int32_t ib_device_container_read(const char *bundle_id, const char *path,
                                 uint8_t **out_data, size_t *out_len, char **error);
int32_t ib_device_container_write(const char *bundle_id, const char *path,
                                  const uint8_t *data, size_t data_len, char **error);
int32_t ib_device_container_delete(const char *bundle_id, const char *path, char **error);
int32_t ib_device_pcap_capture(int32_t duration_ms, int32_t max_packets,
                               uint8_t **out_data, size_t *out_len, char **error);
void ib_device_free_string(char *string);

/* Apple ID login + signing (isideload) */
typedef int32_t (*IbTwoFactorCallback)(void *context, const char *request_json,
                                      char *out_buf, size_t out_len);
int32_t ib_apple_signin(const char *apple_id, const char *password,
                        const char *storage_dir, IbTwoFactorCallback two_factor,
                        void *context, char **out_summary, char **error);
void ib_apple_signout(void);
int32_t ib_apple_signed_in(void);
int32_t ib_apple_sign_ipa(const char *ipa_path, const char *udid,
                          char **out_app_path, char **error);
int32_t ib_apple_sign_and_install_ipa(const char *ipa_path, const char *udid,
                                      char **error);
void ib_apple_free_string(char *string);
void ib_device_free_bytes(uint8_t *bytes, size_t len);

#endif /* IB_RPPAIRING_H */
