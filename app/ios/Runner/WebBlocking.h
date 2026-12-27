#include <stdint.h>
#include <stddef.h>

typedef void (*ReceiveRules)(const uint8_t *, size_t, void *);
void web_blocking_script(uint8_t, ReceiveRules, void *);
void web_blocking_identifier(uint8_t, const char *, ReceiveRules, void *);
void web_blocking_apple(uint8_t, ReceiveRules, void *);
