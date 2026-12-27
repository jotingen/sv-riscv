#include "Vriscv_tests_tb.h"
#include "verilated.h"

int main(int argc, char **argv)
{
   VerilatedContext context;
   context.commandArgs(argc, argv);
#if VM_TRACE
   context.traceEverOn(true);
#endif
   Vriscv_tests_tb model{&context};
   model.clock = 0;
   model.eval();
   while (!context.gotFinish()) {
      context.timeInc(5000);  // 5 ns in the testbench's 1 ps precision.
      model.clock = !model.clock;
      model.eval();
   }
   model.final();
   return 0;
}
