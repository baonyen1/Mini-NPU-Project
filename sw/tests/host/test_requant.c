/* requant.h compiled for the PC and compared with the golden model: test_requant < vectors.txt */
#include <stdio.h>
#include "../../net/requant.h"

int main(void)
{
    long n = 0, bad = 0;
    int acc, m, s, y;
    while (scanf("%d %d %d %d", &acc, &m, &s, &y) == 4) {
        int got = requant(acc, m, s);
        n++;
        if (got != y && bad++ < 5) printf("requant(%d, %d, %d) = %d, golden %d\n", acc, m, s, got, y);
    }
    printf("test_requant: %ld vectors, %ld wrong\n", n, bad);
    return n < 10000 || bad != 0;
}
