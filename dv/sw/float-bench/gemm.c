#include "bench.h"

#ifdef SINGLE_PRECISION
typedef float scalar;
#else
typedef double scalar;
#endif

static scalar left[N][N], right_transposed[N][N], result[N][N];

static int left_entry(int i, int k)
{
   return (3 * i + 5 * k) % 11 - 5;
}

static int right_entry(int k, int j)
{
   return (7 * j + 2 * k) % 13 - 6;
}

static void generate(void)
{
   for (int i = 0; i < N; ++i) {
      for (int j = 0; j < N; ++j) {
         left[i][j] = left_entry(i, j);
         right_transposed[i][j] = right_entry(j, i);
      }
   }
}

static int compute(void)
{
   for (int i = 0; i < N; ++i) {
      for (int j = 0; j < N; ++j) {
         scalar sum = 0;
         for (int k = 0; k < N; ++k)
            sum += left[i][k] * right_transposed[j][k];
         result[i][j] = sum;
      }
   }
   return 1;
}

static int validate(void)
{
   for (int i = 0; i < N; ++i) {
      for (int j = 0; j < N; ++j) {
         int exact = 0;
         for (int k = 0; k < N; ++k)
            exact += left_entry(i, k) * right_entry(k, j);
         if (result[i][j] != exact)
            return 0;
      }
   }
   return 1;
}
