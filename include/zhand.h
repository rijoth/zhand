#ifndef ZHAND_H
#define ZHAND_H
#ifdef __cplusplus
extern "C" {
#endif
/* Optional C ABI over the zhand Zig SDK (JSON-RPC-style method dispatch). */
unsigned int zhand_abi_version(void);
const char *zhand_version(void);
/* Returns a malloc-allocated JSON object {"ok":true,"result":...} or {"ok":false,"error":...}.
   Returns NULL on allocation/SDK failure. Caller must free with zhand_free. */
char *zhand_call_json(const char *method, const char *params_json);
void zhand_free(char *ptr);
#ifdef __cplusplus
}
#endif
#endif
