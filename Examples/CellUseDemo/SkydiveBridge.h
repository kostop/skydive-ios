#import "SkydiveAudio.h"
#include <stdbool.h>
#include <stdint.h>

// Paired app launches served by the current screenshot loop.
uint64_t skydive_launch_begin(uint32_t target);
uint64_t skydive_launch_bundle(const char *bundle);
int32_t skydive_launch_poll(uint64_t request, bool clear);
bool skydive_launch_available(void);
int32_t skydive_launch_ms(uint64_t request, bool service);
