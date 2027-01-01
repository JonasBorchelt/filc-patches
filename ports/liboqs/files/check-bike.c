#include <stdio.h>

#include "utilities.h"

int main(void)
{
    const volatile uint32_t values[] = {0, 1, UINT32_C(1) << 31, UINT32_MAX};
    for (size_t i = 0; i < sizeof(values) / sizeof(values[0]); ++i) {
        for (size_t j = 0; j < sizeof(values) / sizeof(values[0]); ++j) {
            uint32_t a = values[i];
            uint32_t b = values[j];
            if (secure_cmp32(a, b) != (uint32_t)(a == b) ||
                    secure_l32_mask(a, b) != (a < b ? 0 : UINT32_MAX)) {
                fprintf(stderr, "BIKE comparison failed for boundary pair %zu,%zu\n", i, j);
                return 1;
            }
        }
    }
    puts("LIBOQS_BIKE_BOUNDARIES pairs=16");
    return 0;
}
