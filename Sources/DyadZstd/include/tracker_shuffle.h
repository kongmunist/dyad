#include <stddef.h>
#include <stdint.h>
void tracker_shuffle(uint8_t *dst, const uint8_t *src, size_t count, size_t width, int reverse);
int tracker_imu_shuffle(uint8_t *dst, const uint8_t *src, size_t count, int reverse);
