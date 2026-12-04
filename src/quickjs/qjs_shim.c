#include "qjs_shim.h"
#include "quickjs.h"

#include <stdlib.h>
#include <string.h>

typedef struct {
    const SimplexQjsHost *host;
    int32_t fatal_error;
} ShimState;

static char *dup_bytes(const char *src, size_t len) {
    char *copy = (char *)malloc(len + 1);
    if (!copy) return NULL;
    if (len > 0) memcpy(copy, src, len);
    copy[len] = '\0';
    return copy;
}

static int interrupt_handler(JSRuntime *rt, void *opaque) {
    (void)rt;
    ShimState *st = (ShimState *)opaque;
    if (st->fatal_error != 0) return 1;
    if (st->host && st->host->is_cancelled && st->host->is_cancelled(st->host->ctx)) {
        st->fatal_error = 1;
        return 1;
    }
    return 0;
}

static JSValue js_host_bash(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    ShimState *st = (ShimState *)JS_GetContextOpaque(ctx);
    if (!st || !st->host || !st->host->on_bash) {
        return JS_ThrowInternalError(ctx, "bash host is unavailable");
    }
    if (argc < 1 || !JS_IsString(argv[0])) {
        return JS_ThrowTypeError(ctx, "bash(command) requires a string command");
    }

    size_t cmd_len = 0;
    const char *cmd = JS_ToCStringLen(ctx, &cmd_len, argv[0]);
    if (!cmd) return JS_EXCEPTION;

    const char *reason = NULL;
    size_t reason_len = 0;
    if (argc >= 2 && JS_IsString(argv[1])) {
        reason = JS_ToCStringLen(ctx, &reason_len, argv[1]);
        if (!reason) {
            JS_FreeCString(ctx, cmd);
            return JS_EXCEPTION;
        }
    }

    SimplexQjsBashOut res;
    memset(&res, 0, sizeof(res));
    st->host->on_bash(st->host->ctx, cmd, cmd_len, reason ? reason : "", reason_len, &res);
    JS_FreeCString(ctx, cmd);
    if (reason) JS_FreeCString(ctx, reason);

    if (res.fatal_error != 0) {
        st->fatal_error = res.fatal_error;
        if (st->host->on_bash_free) st->host->on_bash_free(st->host->ctx, &res);
        return JS_ThrowInternalError(ctx, "host execution aborted");
    }

    JSValue obj = JS_NewObject(ctx);
    if (JS_IsException(obj)) {
        if (st->host->on_bash_free) st->host->on_bash_free(st->host->ctx, &res);
        return JS_EXCEPTION;
    }

    JS_SetPropertyStr(ctx, obj, "exitCode", JS_NewInt32(ctx, res.exit_code));
    JS_SetPropertyStr(ctx, obj, "stdout", JS_NewStringLen(ctx, res.stdout_ptr ? res.stdout_ptr : "", res.stdout_len));
    JS_SetPropertyStr(ctx, obj, "stderr", JS_NewStringLen(ctx, res.stderr_ptr ? res.stderr_ptr : "", res.stderr_len));
    JS_SetPropertyStr(ctx, obj, "stdoutBytes", JS_NewInt64(ctx, (int64_t)res.stdout_bytes));
    JS_SetPropertyStr(ctx, obj, "stderrBytes", JS_NewInt64(ctx, (int64_t)res.stderr_bytes));
    JS_SetPropertyStr(ctx, obj, "stdoutTruncated", JS_NewBool(ctx, res.stdout_truncated));
    JS_SetPropertyStr(ctx, obj, "stderrTruncated", JS_NewBool(ctx, res.stderr_truncated));
    if (res.stdout_blob_ptr && res.stdout_blob_len > 0) {
        JS_SetPropertyStr(ctx, obj, "stdoutBlob", JS_NewStringLen(ctx, res.stdout_blob_ptr, res.stdout_blob_len));
    } else {
        JS_SetPropertyStr(ctx, obj, "stdoutBlob", JS_NULL);
    }
    if (res.stderr_blob_ptr && res.stderr_blob_len > 0) {
        JS_SetPropertyStr(ctx, obj, "stderrBlob", JS_NewStringLen(ctx, res.stderr_blob_ptr, res.stderr_blob_len));
    } else {
        JS_SetPropertyStr(ctx, obj, "stderrBlob", JS_NULL);
    }

    if (st->host->on_bash_free) st->host->on_bash_free(st->host->ctx, &res);
    return obj;
}

static JSValue js_host_recall(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    ShimState *st = (ShimState *)JS_GetContextOpaque(ctx);
    if (!st || !st->host || !st->host->on_recall) {
        return JS_ThrowInternalError(ctx, "recall host is unavailable");
    }
    if (argc < 1 || !JS_IsString(argv[0])) {
        return JS_ThrowTypeError(ctx, "recall(query, limit) requires a string query");
    }

    size_t query_len = 0;
    const char *query = JS_ToCStringLen(ctx, &query_len, argv[0]);
    if (!query) return JS_EXCEPTION;

    size_t limit = 5;
    const char *reason = NULL;
    size_t reason_len = 0;
    if (argc >= 2 && !JS_IsUndefined(argv[1]) && !JS_IsNull(argv[1])) {
        if (JS_IsString(argv[1])) {
            reason = JS_ToCStringLen(ctx, &reason_len, argv[1]);
            if (!reason) {
                JS_FreeCString(ctx, query);
                return JS_EXCEPTION;
            }
        } else {
            int32_t lim = 5;
            if (JS_ToInt32(ctx, &lim, argv[1]) < 0) {
                JS_FreeCString(ctx, query);
                return JS_EXCEPTION;
            }
            limit = lim > 0 ? (size_t)lim : 0;
        }
    }
    if (argc >= 3 && !reason && JS_IsString(argv[2])) {
        reason = JS_ToCStringLen(ctx, &reason_len, argv[2]);
        if (!reason) {
            JS_FreeCString(ctx, query);
            return JS_EXCEPTION;
        }
    }

    SimplexQjsRecallOut res;
    memset(&res, 0, sizeof(res));
    st->host->on_recall(st->host->ctx, query, query_len, limit, reason ? reason : "", reason_len, &res);
    JS_FreeCString(ctx, query);
    if (reason) JS_FreeCString(ctx, reason);

    if (res.fatal_error != 0) {
        st->fatal_error = res.fatal_error;
        if (st->host->on_recall_free) st->host->on_recall_free(st->host->ctx, &res);
        return JS_ThrowInternalError(ctx, "host execution aborted");
    }

    if (res.error_ptr && res.error_len > 0) {
        JSValue err = JS_ThrowInternalError(ctx, "%.*s", (int)res.error_len, res.error_ptr);
        if (st->host->on_recall_free) st->host->on_recall_free(st->host->ctx, &res);
        return err;
    }

    JSValue parsed = JS_ParseJSON(ctx, res.json_ptr ? res.json_ptr : "[]", res.json_len, "<recall>");
    if (st->host->on_recall_free) st->host->on_recall_free(st->host->ctx, &res);
    return parsed;
}

static JSValue invoke_mcp_host(
    JSContext *ctx,
    int32_t action,
    const char *a1,
    size_t l1,
    const char *a2,
    size_t l2,
    const char *a3,
    size_t l3,
    size_t limit,
    const char *fallback_json
) {
    ShimState *st = (ShimState *)JS_GetContextOpaque(ctx);
    if (!st || !st->host || !st->host->on_mcp) {
        return JS_ThrowInternalError(ctx, "mcp host is unavailable");
    }

    SimplexQjsMcpOut res;
    memset(&res, 0, sizeof(res));
    st->host->on_mcp(st->host->ctx, action, a1 ? a1 : "", l1, a2 ? a2 : "", l2, a3 ? a3 : "", l3, limit, &res);

    if (res.fatal_error != 0) {
        st->fatal_error = res.fatal_error;
        if (st->host->on_mcp_free) st->host->on_mcp_free(st->host->ctx, &res);
        return JS_ThrowInternalError(ctx, "host execution aborted");
    }

    if (res.error_ptr && res.error_len > 0) {
        JSValue err = JS_ThrowInternalError(ctx, "%.*s", (int)res.error_len, res.error_ptr);
        if (st->host->on_mcp_free) st->host->on_mcp_free(st->host->ctx, &res);
        return err;
    }

    const char *json = res.json_ptr ? res.json_ptr : fallback_json;
    size_t json_len = res.json_ptr ? res.json_len : strlen(fallback_json);
    JSValue parsed = JS_ParseJSON(ctx, json, json_len, "<mcp>");
    if (st->host->on_mcp_free) st->host->on_mcp_free(st->host->ctx, &res);
    return parsed;
}

static JSValue js_host_mcp_servers(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    (void)argc;
    (void)argv;
    return invoke_mcp_host(ctx, 0, "", 0, "", 0, "", 0, 0, "[]");
}

static JSValue js_host_mcp_search(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    if (argc < 1 || !JS_IsString(argv[0])) {
        return JS_ThrowTypeError(ctx, "mcp.search(query, opts?) requires a string query");
    }
    size_t query_len = 0;
    const char *query = JS_ToCStringLen(ctx, &query_len, argv[0]);
    if (!query) return JS_EXCEPTION;

    const char *server = NULL;
    size_t server_len = 0;
    size_t limit = 8;

    if (argc >= 2 && !JS_IsUndefined(argv[1]) && !JS_IsNull(argv[1])) {
        if (JS_IsNumber(argv[1])) {
            int32_t lim = 8;
            if (JS_ToInt32(ctx, &lim, argv[1]) == 0) {
                limit = lim > 0 ? (size_t)lim : 0;
            }
        } else if (JS_IsObject(argv[1])) {
            JSValue srv_val = JS_GetPropertyStr(ctx, argv[1], "server");
            if (JS_IsString(srv_val)) {
                server = JS_ToCStringLen(ctx, &server_len, srv_val);
            }
            JS_FreeValue(ctx, srv_val);

            JSValue lim_val = JS_GetPropertyStr(ctx, argv[1], "limit");
            if (JS_IsNumber(lim_val)) {
                int32_t lim = 8;
                if (JS_ToInt32(ctx, &lim, lim_val) == 0) {
                    limit = lim > 0 ? (size_t)lim : 0;
                }
            }
            JS_FreeValue(ctx, lim_val);
        }
    }

    JSValue out = invoke_mcp_host(ctx, 1, query, query_len, server ? server : "", server_len, "", 0, limit, "[]");
    JS_FreeCString(ctx, query);
    if (server) JS_FreeCString(ctx, server);
    return out;
}

static JSValue js_host_mcp_describe(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    if (argc < 2 || !JS_IsString(argv[0]) || !JS_IsString(argv[1])) {
        return JS_ThrowTypeError(ctx, "mcp.describe(server, tool) requires string server and tool names");
    }
    size_t srv_len = 0;
    const char *srv = JS_ToCStringLen(ctx, &srv_len, argv[0]);
    if (!srv) return JS_EXCEPTION;
    size_t tool_len = 0;
    const char *tool = JS_ToCStringLen(ctx, &tool_len, argv[1]);
    if (!tool) {
        JS_FreeCString(ctx, srv);
        return JS_EXCEPTION;
    }

    JSValue out = invoke_mcp_host(ctx, 2, srv, srv_len, tool, tool_len, "", 0, 0, "null");
    JS_FreeCString(ctx, srv);
    JS_FreeCString(ctx, tool);
    return out;
}

static JSValue js_host_mcp_call(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    if (argc < 2 || !JS_IsString(argv[0]) || !JS_IsString(argv[1])) {
        return JS_ThrowTypeError(ctx, "mcp.call(server, tool, args?) requires string server and tool names");
    }
    size_t srv_len = 0;
    const char *srv = JS_ToCStringLen(ctx, &srv_len, argv[0]);
    if (!srv) return JS_EXCEPTION;
    size_t tool_len = 0;
    const char *tool = JS_ToCStringLen(ctx, &tool_len, argv[1]);
    if (!tool) {
        JS_FreeCString(ctx, srv);
        return JS_EXCEPTION;
    }

    const char *args_json = NULL;
    size_t args_len = 0;
    JSValue stringified = JS_UNDEFINED;
    if (argc >= 3 && !JS_IsUndefined(argv[2]) && !JS_IsNull(argv[2])) {
        if (JS_IsString(argv[2])) {
            args_json = JS_ToCStringLen(ctx, &args_len, argv[2]);
        } else {
            stringified = JS_JSONStringify(ctx, argv[2], JS_UNDEFINED, JS_UNDEFINED);
            if (JS_IsException(stringified)) {
                JS_FreeCString(ctx, srv);
                JS_FreeCString(ctx, tool);
                return JS_EXCEPTION;
            }
            if (JS_IsString(stringified)) {
                args_json = JS_ToCStringLen(ctx, &args_len, stringified);
            }
        }
    }

    JSValue out = invoke_mcp_host(ctx, 3, srv, srv_len, tool, tool_len, args_json ? args_json : "{}", args_json ? args_len : 2, 0, "{}");
    if (args_json) JS_FreeCString(ctx, args_json);
    JS_FreeValue(ctx, stringified);
    JS_FreeCString(ctx, srv);
    JS_FreeCString(ctx, tool);
    return out;
}

static void capture_exception(JSContext *ctx, SimplexQjsExecResult *out) {
    JSValue exc = JS_GetException(ctx);
    size_t msg_len = 0;
    const char *msg = JS_ToCStringLen(ctx, &msg_len, exc);
    JSValue stack_val = JS_GetPropertyStr(ctx, exc, "stack");
    const char *stack = NULL;
    size_t stack_len = 0;
    if (!JS_IsUndefined(stack_val) && !JS_IsNull(stack_val) && !JS_IsException(stack_val)) {
        stack = JS_ToCStringLen(ctx, &stack_len, stack_val);
    }

    if (msg && stack && stack_len > 0) {
        size_t total = msg_len + 1 + stack_len;
        char *buf = (char *)malloc(total + 1);
        if (buf) {
            memcpy(buf, msg, msg_len);
            buf[msg_len] = '\n';
            memcpy(buf + msg_len + 1, stack, stack_len);
            buf[total] = '\0';
            out->value_ptr = buf;
            out->value_len = total;
        }
    } else if (msg) {
        out->value_ptr = dup_bytes(msg, msg_len);
        out->value_len = out->value_ptr ? msg_len : 0;
    } else {
        const char *fallback = "JavaScript error";
        out->value_ptr = dup_bytes(fallback, strlen(fallback));
        out->value_len = out->value_ptr ? strlen(fallback) : 0;
    }

    if (stack) JS_FreeCString(ctx, stack);
    JS_FreeValue(ctx, stack_val);
    if (msg) JS_FreeCString(ctx, msg);
    JS_FreeValue(ctx, exc);
    out->failed = true;
}

void simplex_qjs_exec(
    const char *code_ptr,
    size_t code_len,
    const SimplexQjsHost *host,
    SimplexQjsExecResult *out
) {
    memset(out, 0, sizeof(*out));

    JSRuntime *rt = JS_NewRuntime();
    if (!rt) {
        out->failed = true;
        out->fatal_error = 4;
        return;
    }
    JS_SetMemoryLimit(rt, 64 * 1024 * 1024);
    JS_SetMaxStackSize(rt, 1 * 1024 * 1024);

    ShimState state;
    state.host = host;
    state.fatal_error = 0;
    JS_SetInterruptHandler(rt, interrupt_handler, &state);

    JSContext *ctx = JS_NewContext(rt);
    if (!ctx) {
        JS_FreeRuntime(rt);
        out->failed = true;
        out->fatal_error = 4;
        return;
    }
    JS_SetContextOpaque(ctx, &state);

    JSValue global = JS_GetGlobalObject(ctx);
    JS_SetPropertyStr(ctx, global, "bash", JS_NewCFunction(ctx, js_host_bash, "bash", 1));
    JS_SetPropertyStr(ctx, global, "recall", JS_NewCFunction(ctx, js_host_recall, "recall", 2));
    JSValue mcp_obj = JS_NewObject(ctx);
    JS_SetPropertyStr(ctx, mcp_obj, "servers", JS_NewCFunction(ctx, js_host_mcp_servers, "servers", 0));
    JS_SetPropertyStr(ctx, mcp_obj, "search", JS_NewCFunction(ctx, js_host_mcp_search, "search", 2));
    JS_SetPropertyStr(ctx, mcp_obj, "describe", JS_NewCFunction(ctx, js_host_mcp_describe, "describe", 2));
    JS_SetPropertyStr(ctx, mcp_obj, "call", JS_NewCFunction(ctx, js_host_mcp_call, "call", 3));
    JS_SetPropertyStr(ctx, global, "mcp", mcp_obj);
    JS_FreeValue(ctx, global);

    const char *prefix = "(function() {\n";
    const char *suffix = "\n})()";
    size_t prefix_len = strlen(prefix);
    size_t suffix_len = strlen(suffix);
    size_t wrapped_len = prefix_len + code_len + suffix_len;
    char *wrapped = (char *)malloc(wrapped_len + 1);
    if (!wrapped) {
        JS_FreeContext(ctx);
        JS_FreeRuntime(rt);
        out->failed = true;
        out->fatal_error = 4;
        return;
    }
    memcpy(wrapped, prefix, prefix_len);
    if (code_len > 0) memcpy(wrapped + prefix_len, code_ptr, code_len);
    memcpy(wrapped + prefix_len + code_len, suffix, suffix_len);
    wrapped[wrapped_len] = '\0';

    JSValue val = JS_Eval(ctx, wrapped, wrapped_len, "<codemode>", JS_EVAL_TYPE_GLOBAL);
    free(wrapped);

    if (state.fatal_error != 0) {
        if (JS_IsException(val)) {
            JSValue exc = JS_GetException(ctx);
            JS_FreeValue(ctx, exc);
        } else {
            JS_FreeValue(ctx, val);
        }
        out->failed = true;
        out->fatal_error = state.fatal_error;
        JS_FreeContext(ctx);
        JS_FreeRuntime(rt);
        return;
    }

    if (JS_IsException(val)) {
        capture_exception(ctx, out);
        JS_FreeContext(ctx);
        JS_FreeRuntime(rt);
        return;
    }

    if (JS_IsUndefined(val)) {
        const char *undef_str = "undefined";
        out->value_ptr = dup_bytes(undef_str, strlen(undef_str));
        out->value_len = out->value_ptr ? strlen(undef_str) : 0;
        out->failed = false;
    } else if (JS_IsString(val)) {
        size_t slen = 0;
        const char *s = JS_ToCStringLen(ctx, &slen, val);
        if (s) {
            out->value_ptr = dup_bytes(s, slen);
            out->value_len = out->value_ptr ? slen : 0;
            JS_FreeCString(ctx, s);
        }
        out->failed = false;
    } else {
        JSValue json_val = JS_JSONStringify(ctx, val, JS_UNDEFINED, JS_UNDEFINED);
        if (JS_IsException(json_val)) {
            capture_exception(ctx, out);
        } else if (JS_IsUndefined(json_val)) {
            size_t slen = 0;
            const char *s = JS_ToCStringLen(ctx, &slen, val);
            if (s) {
                out->value_ptr = dup_bytes(s, slen);
                out->value_len = out->value_ptr ? slen : 0;
                JS_FreeCString(ctx, s);
            }
            out->failed = false;
        } else {
            size_t slen = 0;
            const char *s = JS_ToCStringLen(ctx, &slen, json_val);
            if (s) {
                out->value_ptr = dup_bytes(s, slen);
                out->value_len = out->value_ptr ? slen : 0;
                JS_FreeCString(ctx, s);
            }
            out->failed = false;
        }
        JS_FreeValue(ctx, json_val);
    }

    JS_FreeValue(ctx, val);
    JS_FreeContext(ctx);
    JS_FreeRuntime(rt);
}

void simplex_qjs_free_result(SimplexQjsExecResult *res) {
    if (res && res->value_ptr) {
        free(res->value_ptr);
        res->value_ptr = NULL;
        res->value_len = 0;
    }
}
