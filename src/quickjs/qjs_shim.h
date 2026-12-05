#ifndef SIMPLEX_QJS_SHIM_H
#define SIMPLEX_QJS_SHIM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    const char *json_ptr;
    size_t json_len;
    const char *error_ptr;
    size_t error_len;
    bool is_type_error;
    int32_t fatal_error;
} SimplexQjsCallOut;

typedef bool (*SimplexQjsCancelFn)(void *ctx);
typedef void (*SimplexQjsCallFn)(
    void *ctx,
    const char *name_ptr,
    size_t name_len,
    const char *args_json_ptr,
    size_t args_json_len,
    SimplexQjsCallOut *out
);
typedef bool (*SimplexQjsCallStartFn)(
    void *ctx,
    const char *name_ptr,
    size_t name_len,
    const char *args_json_ptr,
    size_t args_json_len,
    uint64_t *call_id_out,
    SimplexQjsCallOut *sync_err_out
);
typedef bool (*SimplexQjsCallPollFn)(
    void *ctx,
    uint32_t timeout_ms,
    uint64_t *call_id_out,
    SimplexQjsCallOut *out
);
typedef void (*SimplexQjsAbortFn)(void *ctx);
typedef void (*SimplexQjsCallFreeFn)(void *ctx, SimplexQjsCallOut *out);

typedef struct {
    void *ctx;
    SimplexQjsCancelFn is_cancelled;
    SimplexQjsCallFn on_call;
    SimplexQjsCallStartFn on_call_start;
    SimplexQjsCallPollFn on_call_poll;
    SimplexQjsAbortFn on_abort_pending;
    SimplexQjsCallFreeFn on_call_free;
} SimplexQjsHost;

typedef struct {
    char *value_ptr;
    size_t value_len;
    bool failed;
    int32_t fatal_error;
} SimplexQjsExecResult;

void simplex_qjs_exec(
    const char *code_ptr,
    size_t code_len,
    const SimplexQjsHost *host,
    SimplexQjsExecResult *out
);

void simplex_qjs_free_result(SimplexQjsExecResult *res);

#endif
