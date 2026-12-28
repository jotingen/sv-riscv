// Randomized program image and a separate aligned load region.
class memory;
   localparam logic [31:0] PROGRAM_BASE = 32'h200;
   localparam int DATA_WORDS = 128;
   localparam int GROUP_HALFWORDS = 4;
   logic [15:0] program_data[];
   logic [31:0] load_data[DATA_WORDS];
   instruction inst = new();

   // Randomized program construction
   function automatic void reset(input int retirements);
      // A forward branch advances at most two groups. Leave room for fetch ahead.
      program_data = new[(2 * retirements + 4) * GROUP_HALFWORDS];
      foreach (load_data[i]) load_data[i] = $urandom();
      for (int group = 0; group < program_data.size(); group += GROUP_HALFWORDS) begin
         for (int slot = 0; slot < GROUP_HALFWORDS;) begin
            int branch_offset;
            logic [31:0] word_data;
            // Both possible forward targets start a group, never the middle of an instruction.
            branch_offset = 2 * (GROUP_HALFWORDS * $urandom_range(2, 1) - slot);
            // The last slot only fits a compressed instruction, so none straddles a group.
            if (slot == GROUP_HALFWORDS - 1 || $urandom_range(99, 0) < 60) begin
               program_data[group + slot] = inst.cdata(branch_offset);
               slot++;
            end else begin
               word_data = inst.data(branch_offset, DATA_WORDS);
               program_data[group + slot] = word_data[15:0];
               program_data[group + slot + 1] = word_data[31:16];
               slot += 2;
            end
         end
      end
   endfunction

   // Fetches return the two halfwords starting at addr; loads index the data region from
   // address 0 because generated LWs are x0-relative.
   // Instruction and data reads
   function automatic logic [31:0] memory_read(input logic [31:0] addr, input bit fetch);
      int unsigned index;
      if (fetch) begin
         index = (addr - PROGRAM_BASE) >> 1;
         if (addr < PROGRAM_BASE || index + 1 >= program_data.size())
            $fatal(1, "Fetch outside randomized program: %h", addr);
         return {program_data[index + 1], program_data[index]};
      end
      if ((addr >> 2) >= DATA_WORDS) $fatal(1, "Load outside randomized data region: %h", addr);
      return load_data[addr >> 2];
   endfunction
endclass
