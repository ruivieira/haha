#include "janet.h"
#include "shim.h"

#include <stdlib.h>
#include <string.h>

/* Janet values are 8-byte unions on all release targets (64-bit). */
typedef char jshim_size_check[(sizeof(Janet) == sizeof(jshim_val)) ? 1 : -1];

static Janet jshim_from(jshim_val value) {
    Janet out;
    memcpy(&out, &value, sizeof(out));
    return out;
}

static jshim_val jshim_to(Janet value) {
    jshim_val out;
    memcpy(&out, &value, sizeof(out));
    return out;
}

int jshim_init(void) {
    return janet_init();
}

void jshim_deinit(void) {
    janet_deinit();
}

void jshim_interrupt(void) {
    janet_interpreter_interrupt(NULL);
}

void *jshim_current_vm(void) {
    return (void *)janet_local_vm();
}

void jshim_interrupt_vm(void *vm) {
    if (vm != NULL) janet_interpreter_interrupt((JanetVM *)vm);
}

void jshim_interrupt_vm_active(void *vm) {
    if (vm != NULL) janet_interpreter_interrupt_active((JanetVM *)vm);
}

void jshim_expire_active_interrupts(void) {
    janet_interpreter_interrupt_active_expire(NULL);
}

void *jshim_vm_snapshot_new(void) {
    return janet_vm_alloc();
}

void jshim_vm_snapshot_free(void *snapshot) {
    if (snapshot != NULL) janet_vm_free((JanetVM *)snapshot);
}

void jshim_vm_store(void *snapshot) {
    if (snapshot != NULL) janet_vm_save((JanetVM *)snapshot);
}

void jshim_vm_load(const void *snapshot) {
    if (snapshot != NULL) janet_vm_load((JanetVM *)snapshot);
}

size_t jshim_gc_block_count(void) {
    return janet_vm_block_count(janet_local_vm());
}

jshim_val jshim_core_env(void) {
    JanetTable *env = janet_core_env(NULL);
    return jshim_to(janet_wrap_table(env));
}

void jshim_env_set(jshim_val env, const char *name, jshim_val value) {
    JanetTable *table = janet_unwrap_table(jshim_from(env));
    janet_def(table, name, jshim_from(value), NULL);
}

/* ----- host callback trampolines ----- */

static JANET_THREAD_LOCAL jshim_host_fn jshim_host_dispatch = NULL;
static JANET_THREAD_LOCAL void *jshim_host_ctx = NULL;

void jshim_set_host_dispatch(jshim_host_fn fn, void *ctx) {
    jshim_host_dispatch = fn;
    jshim_host_ctx = ctx;
}

static Janet jshim_host_trampoline(int32_t index, int32_t argc, Janet *argv) {
    jshim_val out = 0;
    char errbuf[1024];
    errbuf[0] = '\0';
    jshim_val *words = NULL;
    if (argc > 0) {
        words = (jshim_val *)malloc((size_t)argc * sizeof(jshim_val));
        if (words == NULL) {
            janet_panic("out of memory in host callback");
        }
        memcpy(words, argv, (size_t)argc * sizeof(Janet));
    }
    int status = 1;
    if (jshim_host_dispatch != NULL) {
        status = jshim_host_dispatch(jshim_host_ctx, index, argc, words, &out, errbuf, sizeof(errbuf));
    } else {
        strncpy(errbuf, "host callback not configured", sizeof(errbuf) - 1);
    }
    free(words);
    if (status != 0) {
        if (errbuf[0] == '\0') {
            strncpy(errbuf, "host callback failed", sizeof(errbuf) - 1);
        }
        errbuf[sizeof(errbuf) - 1] = '\0';
        janet_panic(errbuf);
        return janet_wrap_nil();
    }
    return jshim_from(out);
}

#define JSHIM_HOST_LIST(OP) \
    OP(0) OP(1) OP(2) OP(3) OP(4) OP(5) OP(6) OP(7) \
    OP(8) OP(9) OP(10) OP(11) OP(12) OP(13) OP(14) OP(15) \
    OP(16) OP(17) OP(18) OP(19) OP(20) OP(21) OP(22) OP(23) \
    OP(24) OP(25) OP(26) OP(27) OP(28) OP(29) OP(30) OP(31)

#define JSHIM_HOST_DEF(N) \
    static Janet jshim_host_cfun_##N(int32_t argc, Janet *argv) { \
        return jshim_host_trampoline((N), argc, argv); \
    }
JSHIM_HOST_LIST(JSHIM_HOST_DEF)
#undef JSHIM_HOST_DEF

#define JSHIM_HOST_REF(N) jshim_host_cfun_##N,
static Janet (*const jshim_host_cfuns[JSHIM_HOST_SLOTS])(int32_t, Janet *) = {
    JSHIM_HOST_LIST(JSHIM_HOST_REF)
};
#undef JSHIM_HOST_REF

void jshim_env_set_host(jshim_val env, const char *name, int32_t index) {
    if (index < 0 || index >= JSHIM_HOST_SLOTS) {
        return;
    }
    JanetTable *table = janet_unwrap_table(jshim_from(env));
    janet_def(table, name, janet_wrap_cfunction(jshim_host_cfuns[index]), NULL);
}

/* ----- value inspection ----- */

int jshim_type(jshim_val value) {
    return (int)janet_type(jshim_from(value));
}

int jshim_is_truthy(jshim_val value) {
    return janet_truthy(jshim_from(value));
}

int jshim_bool(jshim_val value) {
    return janet_unwrap_boolean(jshim_from(value));
}

double jshim_number(jshim_val value) {
    return janet_unwrap_number(jshim_from(value));
}

static int32_t jshim_string_or_symbol_len(Janet value) {
    switch (janet_type(value)) {
        case JANET_STRING:
        case JANET_SYMBOL:
        case JANET_KEYWORD:
            return janet_string_head(janet_unwrap_string(value))->length;
        case JANET_BUFFER:
            return janet_unwrap_buffer(value)->count;
        default:
            return 0;
    }
}

int32_t jshim_bytes_len(jshim_val value) {
    return jshim_string_or_symbol_len(jshim_from(value));
}

const uint8_t *jshim_bytes_ptr(jshim_val value) {
    Janet j = jshim_from(value);
    switch (janet_type(j)) {
        case JANET_STRING:
        case JANET_SYMBOL:
        case JANET_KEYWORD:
            return janet_unwrap_string(j);
        case JANET_BUFFER:
            return janet_unwrap_buffer(j)->data;
        default:
            return NULL;
    }
}

/* ----- constructors ----- */

jshim_val jshim_nil(void) {
    return jshim_to(janet_wrap_nil());
}

jshim_val jshim_true(void) {
    return jshim_to(janet_wrap_true());
}

jshim_val jshim_false(void) {
    return jshim_to(janet_wrap_false());
}

jshim_val jshim_bool_val(int value) {
    return jshim_to(janet_wrap_boolean(value));
}

jshim_val jshim_number_val(double value) {
    return jshim_to(janet_wrap_number(value));
}

jshim_val jshim_s64_val(int64_t value) {
    return jshim_to(janet_wrap_s64(value));
}

jshim_val jshim_u64_val(uint64_t value) {
    return jshim_to(janet_wrap_u64(value));
}

jshim_val jshim_string(const uint8_t *data, int32_t len) {
    return jshim_to(janet_wrap_string(janet_string(data, len)));
}

jshim_val jshim_keyword(const uint8_t *data, int32_t len) {
    return jshim_to(janet_wrap_keyword(janet_keyword(data, len)));
}

jshim_val jshim_symbol(const uint8_t *data, int32_t len) {
    return jshim_to(janet_wrap_symbol(janet_symbol(data, len)));
}

jshim_val jshim_array_new(int32_t capacity) {
    return jshim_to(janet_wrap_array(janet_array(capacity)));
}

jshim_val jshim_array_push(jshim_val array, jshim_val value) {
    JanetArray *a = janet_unwrap_array(jshim_from(array));
    janet_array_push(a, jshim_from(value));
    return array;
}

jshim_val jshim_tuple_new(const jshim_val *values, int32_t count) {
    Janet *items = janet_tuple_begin(count);
    for (int32_t i = 0; i < count; i++) {
        items[i] = jshim_from(values[i]);
    }
    return jshim_to(janet_wrap_tuple(janet_tuple_end(items)));
}

jshim_val jshim_table_new(int32_t capacity) {
    return jshim_to(janet_wrap_table(janet_table(capacity)));
}

void jshim_table_put(jshim_val table, jshim_val key, jshim_val value) {
    JanetTable *t = janet_unwrap_table(jshim_from(table));
    janet_table_put(t, jshim_from(key), jshim_from(value));
}

jshim_val jshim_table_get(jshim_val table, jshim_val key) {
    JanetTable *t = janet_unwrap_table(jshim_from(table));
    return jshim_to(janet_table_get(t, jshim_from(key)));
}

jshim_val jshim_struct_new(const jshim_val *keys, const jshim_val *values, int32_t count) {
    JanetKV *st = janet_struct_begin(count);
    for (int32_t i = 0; i < count; i++) {
        janet_struct_put(st, jshim_from(keys[i]), jshim_from(values[i]));
    }
    return jshim_to(janet_wrap_struct(janet_struct_end(st)));
}

jshim_val jshim_struct_get(jshim_val viewed, jshim_val key) {
    JanetStruct st = janet_unwrap_struct(jshim_from(viewed));
    return jshim_to(janet_struct_get(st, jshim_from(key)));
}

int32_t jshim_len(jshim_val value) {
    Janet j = jshim_from(value);
    switch (janet_type(j)) {
        case JANET_ARRAY:
            return janet_unwrap_array(j)->count;
        case JANET_TUPLE:
            return janet_tuple_length(janet_unwrap_tuple(j));
        case JANET_STRING:
        case JANET_SYMBOL:
        case JANET_KEYWORD:
        case JANET_BUFFER:
            return jshim_string_or_symbol_len(j);
        default:
            return -1;
    }
}

jshim_val jshim_getindex(jshim_val value, int32_t index) {
    Janet j = jshim_from(value);
    switch (janet_type(j)) {
        case JANET_ARRAY: {
            JanetArray *a = janet_unwrap_array(j);
            if (index < 0 || index >= a->count) return jshim_to(janet_wrap_nil());
            return jshim_to(a->data[index]);
        }
        case JANET_TUPLE: {
            JanetTuple t = janet_unwrap_tuple(j);
            if (index < 0 || index >= janet_tuple_length(t)) return jshim_to(janet_wrap_nil());
            return jshim_to(t[index]);
        }
        default:
            return jshim_to(janet_wrap_nil());
    }
}

static int32_t jshim_dict_slots(jshim_val value, const JanetKV **data_out) {
    Janet j = jshim_from(value);
    switch (janet_type(j)) {
        case JANET_TABLE: {
            JanetTable *t = janet_unwrap_table(j);
            *data_out = t->data;
            return t->capacity;
        }
        case JANET_STRUCT: {
            JanetStruct st = janet_unwrap_struct(j);
            *data_out = st;
            return janet_struct_head(st)->capacity;
        }
        default:
            *data_out = NULL;
            return 0;
    }
}

int jshim_dict_next(jshim_val value, int32_t *cursor, jshim_val *key, jshim_val *value_out) {
    const JanetKV *data = NULL;
    int32_t slots = jshim_dict_slots(value, &data);
    int32_t start = cursor != NULL ? *cursor : 0;
    if (start < 0) start = 0;
    for (int32_t i = start; i < slots; i++) {
        if (janet_checktype(data[i].key, JANET_NIL)) continue;
        if (key != NULL) *key = jshim_to(data[i].key);
        if (value_out != NULL) *value_out = jshim_to(data[i].value);
        if (cursor != NULL) *cursor = i + 1;
        return 1;
    }
    if (cursor != NULL) *cursor = slots;
    return 0;
}

uint64_t jshim_identity(jshim_val value) {
    Janet j = jshim_from(value);
    switch (janet_type(j)) {
        case JANET_ARRAY:
            return (uint64_t)(uintptr_t)janet_unwrap_array(j);
        case JANET_TUPLE:
            return (uint64_t)(uintptr_t)janet_unwrap_tuple(j);
        case JANET_TABLE:
            return (uint64_t)(uintptr_t)janet_unwrap_table(j);
        case JANET_STRUCT:
            return (uint64_t)(uintptr_t)janet_unwrap_struct(j);
        default:
            return 0;
    }
}

int32_t jshim_int_type(jshim_val value) {
    Janet j = jshim_from(value);
    if (janet_type(j) != JANET_ABSTRACT) return 0;
    return (int32_t)janet_is_int(j);
}

int64_t jshim_s64(jshim_val value) {
    return janet_unwrap_s64(jshim_from(value));
}

uint64_t jshim_u64(jshim_val value) {
    return janet_unwrap_u64(jshim_from(value));
}

/* ----- GC ----- */

int32_t jshim_gclock(void) {
    return (int32_t)janet_gclock();
}

void jshim_gcunlock(int32_t handle) {
    janet_gcunlock((int)handle);
}

void jshim_gcroot(jshim_val value) {
    janet_gcroot(jshim_from(value));
}

void jshim_gcunroot(jshim_val value) {
    janet_gcunroot(jshim_from(value));
}

/* ----- protected eval and call ----- */

int jshim_eval(jshim_val env_value, const uint8_t *bytes, int32_t len, const char *source, jshim_val *out) {
    JanetTable *env = janet_unwrap_table(jshim_from(env_value));
    const char *src = source != NULL ? source : "<eval>";
    JanetParser *parser = (JanetParser *)janet_abstract(&janet_parser_type, sizeof(JanetParser));
    janet_parser_init(parser);
    Janet parser_value = janet_wrap_abstract(parser);
    janet_gcroot(parser_value);
    JanetString where = janet_cstring(src);
    Janet where_value = janet_wrap_string(where);
    janet_gcroot(where_value);

    int32_t index = 0;
    int done = 0;
    int failed = 0;
    Janet ret = janet_wrap_nil();

    while (!done) {
        while (janet_parser_has_more(parser)) {
            Janet form = janet_parser_produce(parser);
            JanetCompileResult cres = janet_compile(form, env, where);
            if (cres.status == JANET_COMPILE_OK) {
                JanetFunction *fn = janet_thunk(cres.funcdef);
                JanetFiber *fiber = janet_fiber(fn, 64, 0, NULL);
                if (fiber == NULL) {
                    ret = janet_wrap_string(janet_formatc("%s: failed to create fiber", src));
                    failed = 1;
                    done = 1;
                    break;
                }
                fiber->env = env;
                Janet value = janet_wrap_nil();
                JanetSignal signal = janet_continue(fiber, janet_wrap_nil(), &value);
                if (signal == JANET_SIGNAL_INTERRUPT) {
                    janet_interpreter_interrupt_handled(NULL);
                    ret = janet_cstringv("interrupted");
                    failed = 1;
                    done = 1;
                    break;
                }
                if (signal != JANET_SIGNAL_OK && signal != JANET_SIGNAL_EVENT) {
                    ret = value;
                    failed = 1;
                    done = 1;
                    break;
                }
                ret = value;
            } else {
                int32_t line = (int32_t)parser->line;
                int32_t column = (int32_t)parser->column;
                if (cres.error_mapping.line > 0 && cres.error_mapping.column > 0) {
                    line = (int32_t)cres.error_mapping.line;
                    column = (int32_t)cres.error_mapping.column;
                }
                ret = janet_wrap_string(janet_formatc(
                    "%s:%d:%d: compile error: %s",
                    src,
                    (int)line,
                    (int)column,
                    (const char *)cres.error));
                failed = 1;
                done = 1;
                break;
            }
        }
        if (done) break;
        switch (janet_parser_status(parser)) {
            case JANET_PARSE_DEAD:
                done = 1;
                break;
            case JANET_PARSE_ERROR: {
                int32_t line = (int32_t)parser->line;
                int32_t column = (int32_t)parser->column;
                ret = janet_wrap_string(janet_formatc(
                    "%s:%d:%d: parse error: %s",
                    src,
                    (int)line,
                    (int)column,
                    janet_parser_error(parser)));
                failed = 1;
                done = 1;
                break;
            }
            case JANET_PARSE_ROOT:
            case JANET_PARSE_PENDING:
                if (index >= len) {
                    janet_parser_eof(parser);
                } else {
                    janet_parser_consume(parser, bytes[index++]);
                }
                break;
        }
    }

    janet_gcunroot(where_value);
    janet_gcunroot(parser_value);
    if (out != NULL) *out = jshim_to(ret);
    return failed;
}

int jshim_call(jshim_val fn_value, int32_t argc, const jshim_val *argv, jshim_val *out) {
    Janet fn_j = jshim_from(fn_value);
    if (!janet_checktype(fn_j, JANET_FUNCTION)) {
        if (out != NULL) *out = jshim_to(janet_cstringv("expected a function"));
        return 1;
    }
    Janet *args = NULL;
    if (argc > 0) {
        args = (Janet *)malloc((size_t)argc * sizeof(Janet));
        if (args == NULL) {
            if (out != NULL) *out = jshim_to(janet_cstringv("out of memory"));
            return 1;
        }
        for (int32_t i = 0; i < argc; i++) {
            args[i] = jshim_from(argv[i]);
            janet_gcroot(args[i]);
        }
    }
    janet_gcroot(fn_j);
    Janet ret = janet_wrap_nil();
    JanetFiber *fiber = NULL;
    JanetSignal signal = janet_pcall(janet_unwrap_function(fn_j), argc, args, &ret, &fiber);
    janet_gcunroot(fn_j);
    for (int32_t i = 0; i < argc; i++) {
        janet_gcunroot(args[i]);
    }
    free(args);
    int failed = signal != JANET_SIGNAL_OK;
    if (signal == JANET_SIGNAL_INTERRUPT) {
        janet_interpreter_interrupt_handled(NULL);
        ret = janet_cstringv("interrupted");
    }
    if (out != NULL) *out = jshim_to(ret);
    return failed;
}

jshim_val jshim_to_string(jshim_val value) {
    Janet j = jshim_from(value);
    switch (janet_type(j)) {
        case JANET_STRING:
        case JANET_SYMBOL:
        case JANET_KEYWORD:
            return value;
        default: {
            JanetString s = janet_to_string(j);
            return jshim_to(janet_wrap_string(s));
        }
    }
}
