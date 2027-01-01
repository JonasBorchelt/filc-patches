#include <stdio.h>
#include <string.h>

#include <oqs/oqs.h>

int main(void)
{
    OQS_init();
    const char *version = OQS_version();
    int ok = version && strcmp(version, OQS_VERSION_TEXT) == 0 &&
        OQS_KEM_alg_is_enabled(OQS_KEM_alg_ml_kem_1024) &&
        OQS_SIG_alg_is_enabled(OQS_SIG_alg_slh_dsa_pure_shake_256s) &&
        !OQS_CPU_has_extension(OQS_CPU_EXT_AVX2) &&
        !OQS_CPU_has_extension(OQS_CPU_EXT_AES) &&
        !OQS_CPU_has_extension(OQS_CPU_EXT_ARM_NEON);
    OQS_destroy();
    if (!ok) {
        fputs("liboqs consumer check failed\n", stderr);
        return 1;
    }
    puts("LIBOQS_CONSUMER_OK " OQS_VERSION_TEXT);
    return 0;
}
