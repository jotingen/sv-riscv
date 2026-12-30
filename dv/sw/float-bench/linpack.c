#include <float.h>
#include "bench.h"

static double matrix[N][N], rhs[N];

static double magnitude(double x)
{
   return x < 0.0 ? -x : x;
}

static double next_entry(uint32_t *seed)
{
   *seed = (*seed * 3125u) & 0xffffu;
   return ((int)*seed - 32768) * (1.0 / 16384.0);
}

static void generate(void)
{
   uint32_t seed = 1325;
   for (int i = 0; i < N; ++i)
      rhs[i] = 0.0;
   for (int j = 0; j < N; ++j) {
      for (int i = 0; i < N; ++i) {
         matrix[j][i] = next_entry(&seed);
         rhs[i] += matrix[j][i];
      }
   }
}

// Column-major elimination with partial pivoting, then back substitution.
static int compute(void)
{
   for (int k = 0; k < N - 1; ++k) {
      int pivot = k;
      for (int i = k + 1; i < N; ++i)
         if (magnitude(matrix[k][i]) > magnitude(matrix[k][pivot]))
            pivot = i;
      if (matrix[k][pivot] == 0.0)
         return 0;
      if (pivot != k) {
         for (int j = k; j < N; ++j) {
            double tmp = matrix[j][pivot];
            matrix[j][pivot] = matrix[j][k];
            matrix[j][k] = tmp;
         }
         double tmp = rhs[pivot];
         rhs[pivot] = rhs[k];
         rhs[k] = tmp;
      }
      for (int i = k + 1; i < N; ++i)
         matrix[k][i] /= matrix[k][k];
      for (int j = k + 1; j < N; ++j)
         for (int i = k + 1; i < N; ++i)
            matrix[j][i] -= matrix[k][i] * matrix[j][k];
      for (int i = k + 1; i < N; ++i)
         rhs[i] -= matrix[k][i] * rhs[k];
   }
   for (int k = N - 1; k >= 0; --k) {
      if (matrix[k][k] == 0.0)
         return 0;
      rhs[k] /= matrix[k][k];
      for (int i = 0; i < k; ++i)
         rhs[i] -= matrix[k][i] * rhs[k];
   }
   return 1;
}

static int validate(void)
{
   uint32_t seed = 1325;
   double residual[N] = {0}, original_rhs[N] = {0};
   double max_entry = 0.0, max_x = 0.0, max_residual = 0.0;
   for (int j = 0; j < N; ++j) {
      if (!(magnitude(rhs[j] - 1.0) <= 1e-8))
         return 0;
      if (magnitude(rhs[j]) > max_x)
         max_x = magnitude(rhs[j]);
      for (int i = 0; i < N; ++i) {
         double a = next_entry(&seed);
         if (magnitude(a) > max_entry)
            max_entry = magnitude(a);
         original_rhs[i] += a;
         residual[i] += a * rhs[j];
      }
   }
   for (int i = 0; i < N; ++i) {
      double error = magnitude(residual[i] - original_rhs[i]);
      if (error > max_residual)
         max_residual = error;
   }
   return max_residual <= 16.0 * N * max_entry * max_x * DBL_EPSILON;
}

