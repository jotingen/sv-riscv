#include <stdint.h>

volatile uint32_t tohost, console;

static void generate(void);
static int compute(void);
static int validate(void);

static uint32_t cycle(void)
{
   uint32_t value;
   asm volatile("csrr %0, mcycle" : "=r"(value) :: "memory");
   return value;
}

static void report(uint32_t cycles)
{
   const char *label = "Timed cycles: ";
   char digits[10];
   unsigned count = 0;
   while (*label)
      console = *label++;
   do {
      digits[count++] = '0' + cycles % 10;
      cycles /= 10;
   } while (cycles);
   while (count)
      console = digits[--count];
   console = '\n';
}

static __attribute__((noinline)) int benchmark(void)
{
   for (int repeat = 0; repeat < ITERATIONS; ++repeat) {
      generate();
      uint32_t start = cycle();
      int completed = compute();
      uint32_t elapsed = cycle() - start;
      if (!completed || !validate())
         return 1;
      report(elapsed);
   }
   return 0;
}

int main(void)
{
#ifdef HARD_FLOAT
   asm volatile("csrs mstatus, %0" :: "r"(1 << 13) : "memory");
#endif
   return benchmark();
}
