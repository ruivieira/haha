#ifndef HAHA_JANET_SHIM_H
#define HAHA_JANET_SHIM_H

#include <stddef.h>
#include <stdint.h>

/* A Janet value as an opaque 64-bit word. The shim converts between this
 * representation and Janet's native union so Zig never parses janet.h. */
typedef uint64_t jshim_val;

#ifdef __cplusplus
extern "C" {
#endif

int jshim_init(void);
void jshim_deinit(void);
void jshim_interrupt(void);
void *jshim_current_vm(void);
void jshim_interrupt_vm(void *vm);
void jshim_interrupt_vm_active(void *vm);
void jshim_expire_active_interrupts(void);
void *jshim_vm_snapshot_new(void);
void jshim_vm_snapshot_free(void *snapshot);
void jshim_vm_store(void *snapshot);
void jshim_vm_load(const void *snapshot);
size_t jshim_gc_block_count(void);

jshim_val jshim_core_env(void);
void jshim_env_set(jshim_val env, const char *name, jshim_val value);
void jshim_env_set_host(jshim_val env, const char *name, int32_t index);

int jshim_type(jshim_val value);
int jshim_is_truthy(jshim_val value);
int jshim_bool(jshim_val value);
double jshim_number(jshim_val value);
int32_t jshim_bytes_len(jshim_val value);
const uint8_t *jshim_bytes_ptr(jshim_val value);

jshim_val jshim_nil(void);
jshim_val jshim_true(void);
jshim_val jshim_false(void);
jshim_val jshim_bool_val(int value);
jshim_val jshim_number_val(double value);
jshim_val jshim_s64_val(int64_t value);
jshim_val jshim_u64_val(uint64_t value);
jshim_val jshim_string(const uint8_t *data, int32_t len);
jshim_val jshim_keyword(const uint8_t *data, int32_t len);
jshim_val jshim_symbol(const uint8_t *data, int32_t len);

jshim_val jshim_array_new(int32_t capacity);
jshim_val jshim_array_push(jshim_val array, jshim_val value);
jshim_val jshim_tuple_new(const jshim_val *values, int32_t count);
jshim_val jshim_table_new(int32_t capacity);
void jshim_table_put(jshim_val table, jshim_val key, jshim_val value);
jshim_val jshim_table_get(jshim_val table, jshim_val key);
jshim_val jshim_struct_new(const jshim_val *keys, const jshim_val *values, int32_t count);
jshim_val jshim_struct_get(jshim_val st, jshim_val key);

int32_t jshim_len(jshim_val value);
jshim_val jshim_getindex(jshim_val value, int32_t index);
int jshim_dict_next(jshim_val value, int32_t *cursor, jshim_val *key, jshim_val *value_out);
uint64_t jshim_identity(jshim_val value);
int32_t jshim_int_type(jshim_val value);
int64_t jshim_s64(jshim_val value);
uint64_t jshim_u64(jshim_val value);

int32_t jshim_gclock(void);
void jshim_gcunlock(int32_t handle);
void jshim_gcroot(jshim_val value);
void jshim_gcunroot(jshim_val value);

/* Protected evaluation and call. On failure return 1 and store the error
 * value in *out. */
int jshim_eval(jshim_val env, const uint8_t *bytes, int32_t len, const char *source, jshim_val *out);
int jshim_call(jshim_val fn_value, int32_t argc, const jshim_val *argv, jshim_val *out);

/* Convert any Janet value to a Janet string value (for error reporting). */
jshim_val jshim_to_string(jshim_val value);

/* Host callback dispatch. Zig registers one dispatcher; shim installs up to
 * JSHIM_HOST_SLOTS distinct C trampolines. A callback returns 0 on success
 * (writing *out) or nonzero on error (writing a NUL-terminated message into
 * errbuf). */
#define JSHIM_HOST_SLOTS 32

typedef int (*jshim_host_fn)(void *ctx,
                             int32_t index,
                             int32_t argc,
                             const jshim_val *argv,
                             jshim_val *out,
                             char *errbuf,
                             size_t errcap);

void jshim_set_host_dispatch(jshim_host_fn fn, void *ctx);

#ifdef __cplusplus
}
#endif

#endif
