#ifndef FD_CORE_H
#define FD_CORE_H
#include <stdint.h>
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif

// Draft v1 contract probe only. No live capture, input or model connection.
#define FD_ABI_VERSION 1
#define FD_OK 0
#define FD_INVALID 1
#define FD_STALE 2
#define FD_DENIED 3
#define FD_CANCELLED 4
#define FD_BUSY 5
#define FD_INTERNAL 6
#define FD_SEND 1
#define FD_DENY 0
#define FD_APPROVE 1

typedef struct FDMock FDMock;
typedef struct {
    uint64_t generation, frame_id, monotonic_ns;
    int32_t owner_pid;
    uint64_t window_id;
    const uint8_t *jpeg;
    size_t length;
} FDFrame;
typedef struct {
    uint64_t generation, frame_id, window_id, revision;
    int32_t kind;
} FDEffect;

// One serial host worker. Decision runs inline on that worker, never on a
// realtime audio callback. Only cancel may race or reenter. Borrow all input
// buffers and callback context until return. No callbacks after return.
typedef int32_t (*FDHostDecision)(void *context, FDEffect effect);
FDMock *fd_mock_open(int32_t version, uint64_t generation);
void fd_mock_cancel(const FDMock *session); // terminal, nonblocking
void fd_mock_close(FDMock *session); // exactly once, after all calls join
// For the active generation and window, UINT64_MAX cancels the session
// and returns FD_CANCELLED before timestamp or JPEG validation.
int32_t fd_mock_frame(const FDMock *session, FDFrame redacted);
int32_t fd_mock_pcm(const FDMock *session, uint64_t generation, uint64_t monotonic_ns,
                    const int16_t *mono16k, size_t sample_count);
int32_t fd_mock_pointer(const FDMock *session, uint64_t generation, uint64_t monotonic_ns,
                        double x, double y);
int32_t fd_mock_tool(const FDMock *session, uint64_t generation, uint64_t frame_id,
                     const uint8_t *json, size_t length, FDHostDecision decide, void *context);
#ifdef __cplusplus
}
#endif
#endif
