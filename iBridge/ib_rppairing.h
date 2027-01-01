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

#endif /* IB_RPPAIRING_H */
