#include "tracker_shuffle.h"
#include <string.h>

void tracker_shuffle(uint8_t *dst, const uint8_t *src, size_t n, size_t width, int reverse) {
    for (size_t col=0; col<width; ++col)
        for (size_t row=0; row<n; ++row)
            if (reverse) dst[row*width+col]=src[col*n+row];
            else dst[col*n+row]=src[row*width+col];
}

/* Offsets and signed Q16.16 axes remain byte-for-byte exact. The mask restores
 * the original interleaving, including bursts and backwards callback offsets. */
int tracker_imu_shuffle(uint8_t *dst, const uint8_t *src, size_t n, int reverse) {
    size_t masklen=(n+7)/8, na=0;
    if (!reverse) {
        for (size_t i=0;i<n;++i) {
            if (src[i*17+4]!=3 && src[i*17+4]!=9) return -1;
            na += src[i*17+4]==3;
        }
        for (int j=0;j<4;++j) dst[j]=(uint8_t)(n>>(8*j));
        memset(dst+4,0,masklen);
    } else {
        for (size_t i=0;i<n;++i) na += !(src[4+i/8] & (1u<<(i%8)));
    }
    size_t ng=n-na, ai=0, gi=0;
    for (size_t i=0;i<n;++i) {
        int gyro=reverse ? !!(src[4+i/8] & (1u<<(i%8))) : src[i*17+4]==9;
        size_t count=gyro?ng:na, index=gyro?gi++:ai++;
        size_t plane=4+masklen+(gyro?na*16:0);
        if (reverse) dst[i*17+4]=gyro?9:3;
        else if (gyro) dst[4+i/8] |= 1u<<(i%8);
        for (size_t col=0;col<16;++col) {
            size_t field=col<4?col:col+1;
            if (reverse) dst[i*17+field]=src[plane+col*count+index];
            else dst[plane+col*count+index]=src[i*17+field];
        }
    }
    return 0;
}
