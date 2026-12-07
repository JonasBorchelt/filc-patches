/* SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
 *
 * Group 5 (strings): Pure-C11 JSON lexer, UTF-8 byte validator, and string
 * unescaper over a deterministic synthetic multi-megabyte JSON corpus.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define RECORDS 35000
#define PASSES 40

static int validate_utf8(const unsigned char *s, size_t len) {
    size_t i = 0;
    while (i < len) {
        unsigned char c = s[i];
        if (c < 0x80U) {
            i += 1;
        } else if ((c & 0xe0U) == 0xc0U) {
            if (i + 1 >= len || (s[i + 1] & 0xc0U) != 0x80U || c < 0xc2U) return 0;
            i += 2;
        } else if ((c & 0xf0U) == 0xe0U) {
            if (i + 2 >= len || (s[i + 1] & 0xc0U) != 0x80U || (s[i + 2] & 0xc0U) != 0x80U) return 0;
            i += 3;
        } else if ((c & 0xf8U) == 0xf0U) {
            if (i + 3 >= len || (s[i + 1] & 0xc0U) != 0x80U || (s[i + 2] & 0xc0U) != 0x80U ||
                (s[i + 3] & 0xc0U) != 0x80U) return 0;
            i += 4;
        } else {
            return 0;
        }
    }
    return 1;
}

static uint64_t lex_json(const char *s, size_t len, char *scratch) {
    uint64_t h = 1469598103934665603ULL;
    size_t i = 0;
    while (i < len) {
        unsigned char c = (unsigned char)s[i];
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
            i++;
            continue;
        }
        if (c == '{' || c == '}' || c == '[' || c == ']' || c == ':' || c == ',') {
            h = (h ^ c) * 1099511628211ULL;
            i++;
            continue;
        }
        if (c == '"') {
            i++;
            size_t out = 0;
            while (i < len && s[i] != '"') {
                if (s[i] == '\\' && i + 1 < len) {
                    i++;
                    char esc = s[i++];
                    char ch = esc;
                    if (esc == 'n') ch = '\n';
                    else if (esc == 't') ch = '\t';
                    else if (esc == '"') ch = '"';
                    else if (esc == '\\') ch = '\\';
                    scratch[out++] = ch;
                } else {
                    scratch[out++] = s[i++];
                }
            }
            if (i < len && s[i] == '"') i++;
            if (!validate_utf8((const unsigned char *)scratch, out)) {
                fprintf(stderr, "json_lexer_utf8: invalid UTF-8\n");
                exit(1);
            }
            for (size_t k = 0; k < out; ++k)
                h = (h ^ (unsigned char)scratch[k]) * 1099511628211ULL;
            continue;
        }
        if ((c >= '0' && c <= '9') || c == '-') {
            uint64_t val = 0;
            int neg = 0;
            if (c == '-') { neg = 1; i++; }
            while (i < len && s[i] >= '0' && s[i] <= '9') {
                val = val * 10ULL + (uint64_t)(s[i] - '0');
                i++;
            }
            if (i < len && s[i] == '.') {
                i++;
                while (i < len && s[i] >= '0' && s[i] <= '9') {
                    val = val * 10ULL + (uint64_t)(s[i] - '0');
                    i++;
                }
            }
            h = (h ^ (neg ? ~val : val)) * 1099511628211ULL;
            continue;
        }
        if (i + 4 <= len && memcmp(s + i, "true", 4) == 0) {
            h = (h ^ 0x11ULL) * 1099511628211ULL;
            i += 4;
        } else if (i + 5 <= len && memcmp(s + i, "false", 5) == 0) {
            h = (h ^ 0x22ULL) * 1099511628211ULL;
            i += 5;
        } else if (i + 4 <= len && memcmp(s + i, "null", 4) == 0) {
            h = (h ^ 0x33ULL) * 1099511628211ULL;
            i += 4;
        } else {
            fprintf(stderr, "json_lexer_utf8: unexpected byte 0x%02x at %zu\n", c, i);
            exit(1);
        }
    }
    return h;
}

int main(int argc, char **argv) {
    int passes = PASSES;
    if (argc > 1) {
        int v = atoi(argv[1]);
        if (v > 0) passes = v;
    }

    size_t cap = (size_t)RECORDS * 140U + 16U;
    char *doc = (char *)malloc(cap);
    char *scratch = (char *)malloc(512);
    if (!doc || !scratch) {
        fprintf(stderr, "json_lexer_utf8: OOM\n");
        return 1;
    }

    size_t used = 0;
    doc[used++] = '[';
    for (size_t i = 0; i < RECORDS; ++i) {
        int n = snprintf(doc + used, cap - used,
                         "%s{\"id\":%zu,\"ok\":%s,\"name\":\"item\\t#%zu \\xc3\\xbcber \\xe2\\x82\\xac%zu\",\"vals\":[%zu,%zu,-%zu]}",
                         (i > 0 ? "," : ""), i, ((i & 1U) ? "true" : "false"),
                         i, i % 97U, i, i * 3U, i % 19U);
        if (n < 0 || used + (size_t)n + 4 >= cap) {
            fprintf(stderr, "json_lexer_utf8: corpus overflow\n");
            return 1;
        }
        used += (size_t)n;
    }
    doc[used++] = ']';
    doc[used] = '\0';

    uint64_t total = 1469598103934665603ULL;
    for (int p = 0; p < passes; ++p) {
        total = (total * 1099511628211ULL) ^ (lex_json(doc, used, scratch) + (uint64_t)p);
    }

    free(scratch);
    free(doc);
    printf("RESULT json_lexer_utf8 %016llx\n", (unsigned long long)total);
    return 0;
}
