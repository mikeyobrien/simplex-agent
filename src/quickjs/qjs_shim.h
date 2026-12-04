#ifndef SIMPLEX_QJS_SHIM_H
#define SIMPLEX_QJS_SHIM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    int32_t exit_code;
    const char *stdout_ptr;
    size_t stdout_len;
    const char *stderr_ptr;
    size_t stderr_len;
    uint64_t stdout_bytes;
    uint64_t stderr_bytes;
    bool stdout_truncated;
    bool stderr_truncated;
    const char *stdout_blob_ptr;
    size_t stdout_blob_len;
    const char *stderr_blob_ptr;
    size_t stderr_blob_len;
    int32_t fatal_error;
} SimplexQjsBashOut;

typedef struct {
    const char *json_ptr;
    size_t json_len;
    const char *error_ptr;
    size_t error_len;
    int32_t fatal_error;
} SimplexQjsRecallOut;

typedef struct {
    const char *json_ptr;
    size_t json_len;
    const char *error_ptr;
    size_t error_len;
    int32_t fatal_error;
} SimplexQjsMcpOut;

typedef bool (*SimplexQjsCancelFn)(void *ctx);
typedef void (*SimplexQjsBashFn)(
    void *ctx,
    const char *cmd_ptr,
    size_t cmd_len,
    const char *reason_ptr,
    size_t reason_len,
    SimplexQjsBashOut *out
);
typedef void (*SimplexQjsBashFreeFn)(void *ctx, SimplexQjsBashOut *out);
typedef void (*SimplexQjsRecallFn)(
    void *ctx,
    const char *query_ptr,
    size_t query_len,
    size_t limit,
    const char *reason_ptr,
    size_t reason_len,
    SimplexQjsRecallOut *out
);
typedef void (*SimplexQjsRecallFreeFn)(void *ctx, SimplexQjsRecallOut *out);
typedef void (*SimplexQjsMcpFn)(
    void *ctx,
    int32_t action,
    const char *arg1_ptr,
    size_t arg1_len,
    const char *arg2_ptr,
    size_t arg2_len,
    const char *arg3_ptr,
    size_t arg3_len,
    size_t limit,
    SimplexQjsMcpOut *out
);
typedef void (*SimplexQjsMcpFreeFn)(void *ctx, SimplexQjsMcpOut *out);

typedef struct {
    void *ctx;
    SimplexQjsCancelFn is_cancelled;
    SimplexQjsBashFn on_bash;
    SimplexQjsBashFreeFn on_bash_free;
    SimplexQjsRecallFn on_recall;
    SimplexQjsRecallFreeFn on_recall_free;
    SimplexQjsMcpFn on_mcp;
    SimplexQjsMcpFreeFn on_mcp_free;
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
