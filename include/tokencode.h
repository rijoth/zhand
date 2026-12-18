#ifndef TOKENCODE_H
#define TOKENCODE_H
#ifdef __cplusplus
extern "C" {
#endif
/* Optional C ABI over the TokenCode Zig SDK (JSON-RPC-style method dispatch). */
unsigned int tokencode_abi_version(void);
const char *tokencode_version(void);
/* Returns a malloc-allocated JSON object {"ok":true,"result":...} or {"ok":false,"error":...}.
   Returns NULL on allocation/SDK failure. Caller must free with tokencode_free. */
char *tokencode_call_json(const char *method, const char *params_json);
void tokencode_free(char *ptr);
#ifdef __cplusplus
}
#endif
#endif
