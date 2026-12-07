#include "qjs_shim.h"
#include "quickjs.h"

#include <stdlib.h>
#include <string.h>

typedef struct {
    uint64_t id;
    JSValue resolve;
    JSValue reject;
} PendingCall;

typedef struct {
    const SimplexQjsHost *host;
    int32_t fatal_error;
    JSValue last_host_result;
    bool has_last_host_result;
    PendingCall *pending;
    size_t pending_count;
    size_t pending_cap;
} ShimState;

static char *dup_bytes(const char *src, size_t len) {
    char *copy = (char *)malloc(len + 1);
    if (!copy) return NULL;
    if (len > 0) memcpy(copy, src, len);
    copy[len] = '\0';
    return copy;
}

static void record_host_result(JSContext *ctx, ShimState *st, JSValueConst val) {
    if (!st || JS_IsException(val) || JS_IsUndefined(val)) return;
    JS_FreeValue(ctx, st->last_host_result);
    st->last_host_result = JS_DupValue(ctx, val);
    st->has_last_host_result = true;
}

static void free_all_pending(JSContext *ctx, ShimState *st) {
    if (!st) return;
    for (size_t i = 0; i < st->pending_count; i++) {
        JS_FreeValue(ctx, st->pending[i].resolve);
        JS_FreeValue(ctx, st->pending[i].reject);
    }
    free(st->pending);
    st->pending = NULL;
    st->pending_count = 0;
    st->pending_cap = 0;
}

static bool push_pending(ShimState *st, uint64_t id, JSValue resolve, JSValue reject) {
    if (st->pending_count == st->pending_cap) {
        size_t next_cap = st->pending_cap == 0 ? 8 : st->pending_cap * 2;
        PendingCall *next = (PendingCall *)realloc(st->pending, next_cap * sizeof(PendingCall));
        if (!next) return false;
        st->pending = next;
        st->pending_cap = next_cap;
    }
    st->pending[st->pending_count].id = id;
    st->pending[st->pending_count].resolve = resolve;
    st->pending[st->pending_count].reject = reject;
    st->pending_count++;
    return true;
}

static bool pop_pending(ShimState *st, uint64_t id, PendingCall *out) {
    for (size_t i = 0; i < st->pending_count; i++) {
        if (st->pending[i].id == id) {
            *out = st->pending[i];
            st->pending_count--;
            if (i < st->pending_count) {
                st->pending[i] = st->pending[st->pending_count];
            }
            return true;
        }
    }
    return false;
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

static JSValue parse_json_slice(JSContext *ctx, const char *buf, size_t len, const char *filename) {
    char *copy = (char *)malloc(len + 1);
    if (!copy) return JS_ThrowOutOfMemory(ctx);
    if (len > 0 && buf) memcpy(copy, buf, len);
    copy[len] = '\0';
    JSValue parsed = JS_ParseJSON(ctx, copy, len, filename);
    free(copy);
    return parsed;
}

static JSValue make_error_value(JSContext *ctx, const char *msg, size_t len, bool is_type_error) {
    JSValue thrown = is_type_error
        ? JS_ThrowTypeError(ctx, "%.*s", (int)len, msg)
        : JS_ThrowInternalError(ctx, "%.*s", (int)len, msg);
    (void)thrown;
    return JS_GetException(ctx);
}

static void capture_error_value(JSContext *ctx, JSValue exc, SimplexQjsExecResult *out) {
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

static void capture_exception(JSContext *ctx, SimplexQjsExecResult *out) {
    capture_error_value(ctx, JS_GetException(ctx), out);
}

typedef struct {
    const char *name;
    size_t name_len;
    const char *json;
    size_t json_len;
    JSValue json_value;
} HostCallArgs;

static void free_host_call_args(JSContext *ctx, const HostCallArgs *args) {
    if (args->json) JS_FreeCString(ctx, args->json);
    JS_FreeValue(ctx, args->json_value);
    JS_FreeCString(ctx, args->name);
}

static bool read_host_call_args(JSContext *ctx, int argc, JSValueConst *argv, HostCallArgs *args) {
    if (argc < 1 || !JS_IsString(argv[0])) {
        JS_ThrowTypeError(ctx, "host call requires a string name");
        return false;
    }

    *args = (HostCallArgs){ .json_len = 2, .json_value = JS_UNDEFINED };
    args->name = JS_ToCStringLen(ctx, &args->name_len, argv[0]);
    if (!args->name) return false;

    if (argc >= 2 && !JS_IsUndefined(argv[1])) {
        args->json_value = JS_JSONStringify(ctx, argv[1], JS_UNDEFINED, JS_UNDEFINED);
        if (JS_IsException(args->json_value)) {
            free_host_call_args(ctx, args);
            return false;
        }
        if (JS_IsString(args->json_value)) {
            args->json = JS_ToCStringLen(ctx, &args->json_len, args->json_value);
            if (!args->json) {
                free_host_call_args(ctx, args);
                return false;
            }
        }
    }
    return true;
}

static JSValue js_host_call(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    ShimState *st = (ShimState *)JS_GetContextOpaque(ctx);
    if (!st || !st->host || !st->host->on_call) {
        return JS_ThrowInternalError(ctx, "host bridge is unavailable");
    }
    HostCallArgs args;
    if (!read_host_call_args(ctx, argc, argv, &args)) return JS_EXCEPTION;

    SimplexQjsCallOut res = {0};
    st->host->on_call(st->host->ctx, args.name, args.name_len, args.json ? args.json : "[]", args.json_len, &res);
    free_host_call_args(ctx, &args);

    if (res.fatal_error != 0) {
        st->fatal_error = res.fatal_error;
        if (st->host->on_call_free) st->host->on_call_free(st->host->ctx, &res);
        return JS_ThrowInternalError(ctx, "host execution aborted");
    }

    if (res.error_ptr && res.error_len > 0) {
        JSValue err = res.is_type_error
            ? JS_ThrowTypeError(ctx, "%.*s", (int)res.error_len, res.error_ptr)
            : JS_ThrowInternalError(ctx, "%.*s", (int)res.error_len, res.error_ptr);
        if (st->host->on_call_free) st->host->on_call_free(st->host->ctx, &res);
        return err;
    }

    const char *json = res.json_ptr ? res.json_ptr : "null";
    size_t json_len = res.json_ptr ? res.json_len : 4;
    JSValue parsed = parse_json_slice(ctx, json, json_len, "<host>");
    if (st->host->on_call_free) st->host->on_call_free(st->host->ctx, &res);
    record_host_result(ctx, st, parsed);
    return parsed;
}

static JSValue js_host_call_async(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    ShimState *st = (ShimState *)JS_GetContextOpaque(ctx);
    if (!st || !st->host || !st->host->on_call_start || !st->host->on_call_poll) {
        return JS_ThrowInternalError(ctx, "async host bridge is unavailable");
    }
    HostCallArgs args;
    if (!read_host_call_args(ctx, argc, argv, &args)) return JS_EXCEPTION;

    uint64_t call_id = 0;
    SimplexQjsCallOut sync_err = {0};
    bool started = st->host->on_call_start(
        st->host->ctx,
        args.name,
        args.name_len,
        args.json ? args.json : "[]",
        args.json_len,
        &call_id,
        &sync_err
    );
    free_host_call_args(ctx, &args);

    if (!started) {
        if (sync_err.fatal_error != 0) {
            st->fatal_error = sync_err.fatal_error;
            if (st->host->on_call_free) st->host->on_call_free(st->host->ctx, &sync_err);
            return JS_ThrowInternalError(ctx, "host execution aborted");
        }
        JSValue resolving[2] = { JS_UNDEFINED, JS_UNDEFINED };
        JSValue promise = JS_NewPromiseCapability(ctx, resolving);
        if (JS_IsException(promise)) {
            if (st->host->on_call_free) st->host->on_call_free(st->host->ctx, &sync_err);
            return JS_EXCEPTION;
        }
        const char *msg = (sync_err.error_ptr && sync_err.error_len > 0) ? sync_err.error_ptr : "host call failed";
        size_t msg_len = (sync_err.error_ptr && sync_err.error_len > 0) ? sync_err.error_len : strlen(msg);
        JSValue err_val = make_error_value(ctx, msg, msg_len, sync_err.is_type_error);
        if (st->host->on_call_free) st->host->on_call_free(st->host->ctx, &sync_err);
        JSValue r = JS_Call(ctx, resolving[1], JS_UNDEFINED, 1, &err_val);
        JS_FreeValue(ctx, r);
        JS_FreeValue(ctx, err_val);
        JS_FreeValue(ctx, resolving[0]);
        JS_FreeValue(ctx, resolving[1]);
        return promise;
    }

    JSValue resolving[2] = { JS_UNDEFINED, JS_UNDEFINED };
    JSValue promise = JS_NewPromiseCapability(ctx, resolving);
    if (JS_IsException(promise)) {
        return JS_EXCEPTION;
    }
    if (!push_pending(st, call_id, resolving[0], resolving[1])) {
        JS_FreeValue(ctx, resolving[0]);
        JS_FreeValue(ctx, resolving[1]);
        JS_FreeValue(ctx, promise);
        st->fatal_error = 4;
        return JS_ThrowOutOfMemory(ctx);
    }
    return promise;
}

static void settle_pending_call(JSContext *ctx, ShimState *st, uint64_t call_id, SimplexQjsCallOut *res) {
    PendingCall pc;
    bool found = pop_pending(st, call_id, &pc);

    if (res->fatal_error != 0) {
        st->fatal_error = res->fatal_error;
        if (st->host->on_call_free) st->host->on_call_free(st->host->ctx, res);
        if (found) {
            JS_FreeValue(ctx, pc.resolve);
            JS_FreeValue(ctx, pc.reject);
        }
        return;
    }

    if (!found) {
        if (st->host->on_call_free) st->host->on_call_free(st->host->ctx, res);
        return;
    }

    if (res->error_ptr && res->error_len > 0) {
        JSValue err_val = make_error_value(ctx, res->error_ptr, res->error_len, res->is_type_error);
        if (st->host->on_call_free) st->host->on_call_free(st->host->ctx, res);
        JSValue r = JS_Call(ctx, pc.reject, JS_UNDEFINED, 1, &err_val);
        JS_FreeValue(ctx, r);
        JS_FreeValue(ctx, err_val);
    } else {
        const char *json = res->json_ptr ? res->json_ptr : "null";
        size_t json_len = res->json_ptr ? res->json_len : 4;
        JSValue parsed = parse_json_slice(ctx, json, json_len, "<host>");
        if (st->host->on_call_free) st->host->on_call_free(st->host->ctx, res);
        if (JS_IsException(parsed)) {
            JSValue err_val = JS_GetException(ctx);
            JSValue r = JS_Call(ctx, pc.reject, JS_UNDEFINED, 1, &err_val);
            JS_FreeValue(ctx, r);
            JS_FreeValue(ctx, err_val);
        } else {
            record_host_result(ctx, st, parsed);
            JSValue r = JS_Call(ctx, pc.resolve, JS_UNDEFINED, 1, &parsed);
            JS_FreeValue(ctx, r);
            JS_FreeValue(ctx, parsed);
        }
    }

    JS_FreeValue(ctx, pc.resolve);
    JS_FreeValue(ctx, pc.reject);
}

static bool drain_microtasks(JSRuntime *rt, ShimState *st) {
    while (st->fatal_error == 0) {
        JSContext *pctx = NULL;
        int ret = JS_ExecutePendingJob(rt, &pctx);
        if (ret == 0) return true;
        if (ret < 0) {
            if (pctx) {
                JSValue exc = JS_GetException(pctx);
                JS_FreeValue(pctx, exc);
            }
            return false;
        }
    }
    return false;
}

static const char *host_prelude =
    "(function(h,ha){"
    "if(!ha)ha=async function(name,args){return h(name,args);};"
    "var _logs=[],_logBytes=0,_maxLog=65536;"
    "function _fmt(a){if(typeof a==='string')return a;try{var j=JSON.stringify(a);if(j!==undefined)return j;}catch(_){}return String(a);}"
    "function _emit(args){if(_logBytes>=_maxLog)return;var s=Array.prototype.map.call(args,_fmt).join(' ');_logs.push(s);_logBytes+=s.length+1;}"
    "globalThis.__simplex_take_logs=function(){return _logs.length?_logs.join('\\n'):'';};"
    "globalThis.console={log:function(){_emit(arguments);},info:function(){_emit(arguments);},warn:function(){_emit(arguments);},error:function(){_emit(arguments);}};"
    "globalThis.print=function(){_emit(arguments);};"
    "globalThis.bash=async function(cmd){"
    "if(Array.isArray(cmd)){"
    "if(cmd.length===0)throw new TypeError('bash(argv, opts?) requires a non-empty string array');"
    "for(var i=0;i<cmd.length;i++){if(typeof cmd[i]!=='string')throw new TypeError('bash(argv, opts?) requires every argv element to be a string');}"
    "if(cmd[0].length===0)throw new TypeError('bash(argv, opts?) requires a non-empty executable in argv[0]');"
    "}else if(typeof cmd!=='string'){"
    "throw new TypeError('bash(commandOrArgv, opts?) requires a string command or non-empty string[] argv');"
    "}"
    "return ha('bash',Array.prototype.slice.call(arguments));"
    "};"
    "globalThis.jobs={"
    "list:function(){return h('jobs.list',[]);},"
    "status:function(id){return h('jobs.status',[id]);},"
    "tail:function(){return h('jobs.tail',Array.prototype.slice.call(arguments));},"
    "send:function(){return h('jobs.send',Array.prototype.slice.call(arguments));},"
    "kill:function(id){return h('jobs.kill',[id]);}"
    "};"
    "globalThis.readFile=function(){return h('readFile',Array.prototype.slice.call(arguments));};"
    "globalThis.writeFile=function(){return h('writeFile',Array.prototype.slice.call(arguments));};"
    "globalThis.recall=function(){return ha('recall',Array.prototype.slice.call(arguments));};"
    "globalThis.mcp={"
    "servers:function(){return ha('mcp.servers',[]);},"
    "search:function(){return ha('mcp.search',Array.prototype.slice.call(arguments));},"
    "describe:function(){return ha('mcp.describe',Array.prototype.slice.call(arguments));},"
    "call:function(){return ha('mcp.call',Array.prototype.slice.call(arguments));},"
    "resources:async function(server){"
    "  const names = server === undefined ? (await ha('mcp.servers', [])).map(s => s.name) : [server];"
    "  const listed = [];"
    "  for (const name of names) {"
    "    const resources = await ha('mcp.resources', [name]);"
    "    for (const resource of resources) listed.push({...resource, server: name});"
    "  }"
    "  return listed;"
    "},"
    "readResource:function(){return ha('mcp.readResource',Array.prototype.slice.call(arguments));}"
    "};"
    "globalThis.delegate={"
    "models:function(){return h('delegate.models',Array.prototype.slice.call(arguments));},"
    "start:function(){return h('delegate.start',Array.prototype.slice.call(arguments));},"
    "wake:function(){return h('delegate.wake',Array.prototype.slice.call(arguments));},"
    "wakeNow:function(){return h('delegate.wakeNow',Array.prototype.slice.call(arguments));},"
    "snooze:function(){return h('delegate.snooze',Array.prototype.slice.call(arguments));},"
    "handoff:function(){return h('delegate.handoff',Array.prototype.slice.call(arguments));},"
    "list:function(){return h('delegate.list',[]);},"
    "open:function(){return h('delegate.open',Array.prototype.slice.call(arguments));},"
    "steer:function(){return h('delegate.steer',Array.prototype.slice.call(arguments));},"
    "answer:function(){return h('delegate.answer',Array.prototype.slice.call(arguments));},"
    "done:function(){return h('delegate.done',Array.prototype.slice.call(arguments));},"
    "cancel:function(){return h('delegate.cancel',Array.prototype.slice.call(arguments));},"
    "status:function(){return h('delegate.status',[]);},"
    "progress:function(){return h('delegate.progress',Array.prototype.slice.call(arguments));},"
    "split:function(){return h('delegate.split',Array.prototype.slice.call(arguments));},"
    "question:function(){return h('delegate.question',Array.prototype.slice.call(arguments));},"
    "finish:function(){return h('delegate.finish',Array.prototype.slice.call(arguments));}"
    "};"
    "})(globalThis.__simplex_host,globalThis.__simplex_host_async);"
    "delete globalThis.__simplex_host;delete globalThis.__simplex_host_async;";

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
    memset(&state, 0, sizeof(state));
    state.host = host;
    state.last_host_result = JS_UNDEFINED;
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
    JS_SetPropertyStr(ctx, global, "__simplex_host", JS_NewCFunction(ctx, js_host_call, "__simplex_host", 2));
    if (host && host->on_call_start && host->on_call_poll) {
        JS_SetPropertyStr(ctx, global, "__simplex_host_async", JS_NewCFunction(ctx, js_host_call_async, "__simplex_host_async", 2));
    }
    JS_FreeValue(ctx, global);

    JSValue prelude_res = JS_Eval(ctx, host_prelude, strlen(host_prelude), "<prelude>", JS_EVAL_TYPE_GLOBAL);
    JS_FreeValue(ctx, prelude_res);

    char *raw_code = dup_bytes(code_ptr ? code_ptr : "", code_len);
    if (!raw_code) {
        out->failed = true;
        out->fatal_error = 4;
        goto cleanup;
    }

    JSValue val = JS_UNDEFINED;
    JSValue compiled = JS_Eval(ctx, raw_code, code_len, "<codemode>", JS_EVAL_TYPE_GLOBAL | JS_EVAL_FLAG_COMPILE_ONLY);
    free(raw_code);

    if (!JS_IsException(compiled)) {
        val = JS_EvalFunction(ctx, compiled);
    } else {
        JSValue compile_exc = JS_GetException(ctx);
        JS_FreeValue(ctx, compile_exc);

        const char *prefix = "(async function() {\n";
        const char *suffix = "\n})()";
        size_t prefix_len = strlen(prefix);
        size_t suffix_len = strlen(suffix);
        size_t wrapped_len = prefix_len + code_len + suffix_len;
        char *wrapped = (char *)malloc(wrapped_len + 1);
        if (!wrapped) {
            out->failed = true;
            out->fatal_error = 4;
            goto cleanup;
        }
        memcpy(wrapped, prefix, prefix_len);
        if (code_len > 0) memcpy(wrapped + prefix_len, code_ptr, code_len);
        memcpy(wrapped + prefix_len + code_len, suffix, suffix_len);
        wrapped[wrapped_len] = '\0';

        val = JS_Eval(ctx, wrapped, wrapped_len, "<codemode>", JS_EVAL_TYPE_GLOBAL);
        free(wrapped);
    }

    bool stalled_promise = false;
    if (state.fatal_error == 0 && !JS_IsException(val) && JS_IsPromise(val)) {
        while (state.fatal_error == 0 && JS_PromiseState(ctx, val) == JS_PROMISE_PENDING) {
            drain_microtasks(rt, &state);
            if (state.fatal_error != 0 || JS_PromiseState(ctx, val) != JS_PROMISE_PENDING) {
                break;
            }
            if (host && host->is_cancelled && host->is_cancelled(host->ctx)) {
                state.fatal_error = 1;
                break;
            }
            if (state.pending_count == 0) {
                stalled_promise = true;
                break;
            }
            uint64_t done_id = 0;
            SimplexQjsCallOut res;
            memset(&res, 0, sizeof(res));
            if (host && host->on_call_poll && host->on_call_poll(host->ctx, 25, &done_id, &res)) {
                settle_pending_call(ctx, &state, done_id, &res);
            }
        }
    }

    if (host && host->on_abort_pending) {
        host->on_abort_pending(host->ctx);
    }

    if (state.fatal_error != 0) {
        if (JS_IsException(val)) {
            JSValue exc = JS_GetException(ctx);
            JS_FreeValue(ctx, exc);
        } else {
            JS_FreeValue(ctx, val);
        }
        out->failed = true;
        out->fatal_error = state.fatal_error;
        goto cleanup;
    }

    if (stalled_promise) {
        JS_FreeValue(ctx, val);
        const char *msg = "codemode script returned a Promise that never settled";
        out->value_ptr = dup_bytes(msg, strlen(msg));
        out->value_len = out->value_ptr ? strlen(msg) : 0;
        out->failed = true;
        goto cleanup;
    }

    if (JS_IsException(val)) {
        capture_exception(ctx, out);
        goto cleanup;
    }

    if (JS_IsPromise(val)) {
        JSPromiseStateEnum pstate = JS_PromiseState(ctx, val);
        JSValue pres = JS_PromiseResult(ctx, val);
        JS_FreeValue(ctx, val);
        if (pstate == JS_PROMISE_REJECTED) {
            capture_error_value(ctx, pres, out);
            goto cleanup;
        }
        val = pres;
    }

    JSValue logs_val = JS_Eval(ctx, "__simplex_take_logs()", 21, "<logs>", JS_EVAL_TYPE_GLOBAL);
    const char *logs_cstr = NULL;
    size_t logs_len = 0;
    if (!JS_IsException(logs_val) && JS_IsString(logs_val)) {
        logs_cstr = JS_ToCStringLen(ctx, &logs_len, logs_val);
    }

    if (JS_IsUndefined(val) && logs_len == 0 && state.has_last_host_result) {
        val = JS_DupValue(ctx, state.last_host_result);
    }

    if (logs_len > 0 && (JS_IsUndefined(val) || JS_IsNull(val))) {
        out->value_ptr = dup_bytes(logs_cstr, logs_len);
        out->value_len = out->value_ptr ? logs_len : 0;
        out->failed = false;
    } else if (JS_IsUndefined(val)) {
        const char *undef_str = "undefined";
        out->value_ptr = dup_bytes(undef_str, strlen(undef_str));
        out->value_len = out->value_ptr ? strlen(undef_str) : 0;
        out->failed = false;
    } else {
        const char *val_cstr = NULL;
        size_t val_len = 0;
        JSValue json_val = JS_UNDEFINED;
        bool val_ok = true;
        if (JS_IsString(val)) {
            val_cstr = JS_ToCStringLen(ctx, &val_len, val);
        } else {
            json_val = JS_JSONStringify(ctx, val, JS_UNDEFINED, JS_UNDEFINED);
            if (JS_IsException(json_val)) {
                capture_exception(ctx, out);
                val_ok = false;
            } else if (JS_IsUndefined(json_val)) {
                val_cstr = JS_ToCStringLen(ctx, &val_len, val);
            } else {
                val_cstr = JS_ToCStringLen(ctx, &val_len, json_val);
            }
        }
        if (val_ok) {
            if (logs_len > 0 && val_cstr) {
                size_t total = logs_len + 1 + val_len;
                char *buf = (char *)malloc(total + 1);
                if (buf) {
                    memcpy(buf, logs_cstr, logs_len);
                    buf[logs_len] = '\n';
                    memcpy(buf + logs_len + 1, val_cstr, val_len);
                    buf[total] = '\0';
                    out->value_ptr = buf;
                    out->value_len = total;
                }
            } else if (val_cstr) {
                out->value_ptr = dup_bytes(val_cstr, val_len);
                out->value_len = out->value_ptr ? val_len : 0;
            }
            out->failed = false;
        }
        if (val_cstr) JS_FreeCString(ctx, val_cstr);
        JS_FreeValue(ctx, json_val);
    }

    if (logs_cstr) JS_FreeCString(ctx, logs_cstr);
    JS_FreeValue(ctx, logs_val);
    JS_FreeValue(ctx, val);

cleanup:
    free_all_pending(ctx, &state);
    JS_FreeValue(ctx, state.last_host_result);
    JS_FreeContext(ctx);
    JS_FreeRuntime(rt);
}

void simplex_qjs_free_result(SimplexQjsExecResult *res) {
    if (!res) return;
    free(res->value_ptr);
    res->value_ptr = NULL;
    res->value_len = 0;
}
