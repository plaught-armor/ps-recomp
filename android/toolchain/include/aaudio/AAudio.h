// The types and constants of AAudio (Android's audio API) that SDL's AAudio
// driver names, for toolchain.sh's build: SDL opens libaaudio.so itself and
// declares its functions (SDL_aaudiofuncs.h). The values are the API's, fixed
// since Android 8.
#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <time.h>

typedef struct AAudioStreamStruct AAudioStream;
typedef struct AAudioStreamBuilderStruct AAudioStreamBuilder;
typedef int32_t aaudio_result_t;
typedef int32_t aaudio_direction_t;
typedef int32_t aaudio_format_t;
typedef int32_t aaudio_stream_state_t;
typedef int32_t aaudio_sharing_mode_t;
typedef int32_t aaudio_performance_mode_t;
typedef int32_t aaudio_usage_t;
typedef int32_t aaudio_content_type_t;
typedef int32_t aaudio_input_preset_t;
typedef int32_t aaudio_allowed_capture_policy_t;
typedef int32_t aaudio_session_id_t;
typedef int32_t aaudio_data_callback_result_t;

enum { AAUDIO_DIRECTION_OUTPUT, AAUDIO_DIRECTION_INPUT };
enum { AAUDIO_FORMAT_INVALID = -1, AAUDIO_FORMAT_UNSPECIFIED, AAUDIO_FORMAT_PCM_I16, AAUDIO_FORMAT_PCM_FLOAT };
enum { AAUDIO_OK = 0, AAUDIO_ERROR_DISCONNECTED = -899, AAUDIO_ERROR_INVALID_STATE = -895 };
enum { AAUDIO_CALLBACK_RESULT_CONTINUE, AAUDIO_CALLBACK_RESULT_STOP };
enum {
	AAUDIO_STREAM_STATE_UNINITIALIZED,
	AAUDIO_STREAM_STATE_UNKNOWN,
	AAUDIO_STREAM_STATE_OPEN,
	AAUDIO_STREAM_STATE_STARTING,
	AAUDIO_STREAM_STATE_STARTED,
	AAUDIO_STREAM_STATE_PAUSING,
	AAUDIO_STREAM_STATE_PAUSED,
	AAUDIO_STREAM_STATE_FLUSHING,
	AAUDIO_STREAM_STATE_FLUSHED,
	AAUDIO_STREAM_STATE_STOPPING,
	AAUDIO_STREAM_STATE_STOPPED,
	AAUDIO_STREAM_STATE_CLOSING,
	AAUDIO_STREAM_STATE_CLOSED,
	AAUDIO_STREAM_STATE_DISCONNECTED,
};

typedef aaudio_data_callback_result_t (*AAudioStream_dataCallback)(AAudioStream *stream, void *userData, void *audioData, int32_t numFrames);
typedef void (*AAudioStream_errorCallback)(AAudioStream *stream, void *userData, aaudio_result_t error);
