#pragma once
#if defined(__APPLE__) && !DEBUG
#include <os/signpost.h>
inline os_log_t cxoRawLog() {
    static os_log_t log = os_log_create("CXOFilmPack", "RAW");
    return log;
}
#define CXO_TIMED(label, expression) ([&]() -> decltype(auto) { \
    auto log = cxoRawLog(); \
    auto id = os_signpost_id_generate(log); \
    os_signpost_interval_begin(log, id, label); \
    struct End { os_log_t target; os_signpost_id_t token; \
        ~End() { os_signpost_interval_end(target, token, label); } \
    } endTrace{log, id}; \
    return (expression); \
}())
#else
#define CXO_TIMED(label, expression) (expression)
#endif
