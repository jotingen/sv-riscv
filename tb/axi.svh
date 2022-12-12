//Classes for AXI interfaces

import axi4_pkg::*;

//AR

class axi_ar_s_driver;
   rand logic ready;

   constraint c_ready {
      ready dist {
         0 := 5,
         1 := 95
      };
   }
endclass

axi4_pkg::ar_m AXI_AR_M_queue[1:0][$];
class axi_ar_m_monitor;

   function automatic void reset(string tag);
      AXI_AR_M_queue[tag.atoi()].delete();
   endfunction

   function run(string tag, axi4_pkg::ar_s AXI_AR_S, axi4_pkg::ar_m AXI_AR_M);
      if (AXI_AR_M.ARVALID & AXI_AR_S.ARREADY) begin
         $display("%0t [AXI AR %s] %p", $time, tag, AXI_AR_M);
         AXI_AR_M_queue[tag.atoi()].push_back(AXI_AR_M);
         $display("%0t [AXI AR %s] Done", $time, tag);
      end
   endfunction
endclass

//R

class axi_r_s_driver;
   axi4_pkg::r_s AXI_R_S;
   function run(string tag, axi4_pkg::r_m AXI_R_M);
      AXI_R_S = {$bits(axi4_pkg::r_s) {'x}};
      AXI_R_S.RVALID = '0;
      //Randomly check to send data
      if ($urandom_range(0, 1)) begin
         //If M is ready
         if (AXI_R_M.RREADY) begin
            //If there is an AR entry
            if (AXI_AR_M_queue[tag.atoi()].size() > 0) begin
               int random_ndx = $urandom_range(0, AXI_AR_M_queue[tag.atoi()].size() - 1);
               axi4_pkg::ar_m ar_item = AXI_AR_M_queue[tag.atoi()][random_ndx];
               AXI_AR_M_queue[tag.atoi()].delete(random_ndx);
               AXI_R_S.RVALID = '1;
               AXI_R_S.RID = ar_item.ARID;
               AXI_R_S.RDATA[31:0] = mem.memory_read(ar_item.ARADDR[31:0]);
               $display("%0t [AXI R %s] %p", $time, tag, AXI_R_S);
            end
         end
      end
   endfunction
endclass

//AW

class axi_aw_s_driver;
   rand logic ready;

   constraint c_ready {
      ready dist {
         0 := 5,
         1 := 95
      };
   }
endclass

axi4_pkg::aw_m AXI_AW_M_queue[1:0][$];
class axi_aw_m_monitor;

   function automatic void reset(string tag);
      AXI_AW_M_queue[tag.atoi()].delete();
   endfunction

   function run(string tag, axi4_pkg::aw_s AXI_AW_S, axi4_pkg::aw_m AXI_AW_M);
      if (AXI_AW_M.AWVALID & AXI_AW_S.AWREADY) begin
         $display("%0t [AXI AW %s] %p", $time, tag, AXI_AW_M);
         AXI_AW_M_queue[tag.atoi()].push_back(AXI_AW_M);
         $display("%0t [AXI AW %s] Done", $time, tag);
      end
   endfunction
endclass

//W

class axi_w_s_driver;
   rand logic ready;

   constraint c_ready {
      ready dist {
         0 := 5,
         1 := 95
      };
   }
endclass

axi4_pkg::w_m AXI_W_M_queue[1:0][$];
class axi_w_m_monitor;

   function automatic void reset(string tag);
      AXI_W_M_queue[tag.atoi()].delete();
   endfunction

   function run(string tag, axi4_pkg::w_s AXI_W_S, axi4_pkg::w_m AXI_W_M);
      if (AXI_W_M.WVALID & AXI_W_S.WREADY) begin
         $display("%0t [AXI W %s] %p", $time, tag, AXI_W_M);
         AXI_W_M_queue[tag.atoi()].push_back(AXI_W_M);
         $display("%0t [AXI W %s] Done", $time, tag);
      end
   endfunction
endclass

//B

class axi_b_s_driver;
   axi4_pkg::b_s AXI_B_S;
   function run(string tag, axi4_pkg::b_m AXI_B_M);
      AXI_B_S = {$bits(axi4_pkg::b_s) {'x}};
      AXI_B_S.BVALID = '0;
      //Randomly check to send data
      if ($urandom_range(0, 1)) begin
         //If M is ready
         if (AXI_B_M.BREADY) begin
            //If there is an AW entry
            if (AXI_AW_M_queue[tag.atoi()].size() > 0) begin
               int aw_ndx = $urandom_range(0, AXI_AW_M_queue[tag.atoi()].size() - 1);
               //And if there is a matching W entry
               if (AXI_W_M_queue[tag.atoi()].size() > 0) begin
                  for (int w_ndx = 0; w_ndx < AXI_W_M_queue[tag.atoi()].size(); w_ndx++) begin
                     if (AXI_AW_M_queue[tag.atoi()][aw_ndx].AWID == AXI_W_M_queue[tag.atoi()][w_ndx].WID) begin
                        axi4_pkg::aw_m aw_item = AXI_AW_M_queue[tag.atoi()][aw_ndx];
                        axi4_pkg::w_m  w_item = AXI_W_M_queue[tag.atoi()][w_ndx];
                        AXI_AW_M_queue[tag.atoi()].delete(aw_ndx);
                        AXI_W_M_queue[tag.atoi()].delete(w_ndx);
                        mem.memory_write(aw_item.AWADDR[31:0], w_item.WDATA[31:0]);
                        AXI_B_S.BVALID = '1;
                        AXI_B_S.BID = aw_item.AWID;
                        $display("%0t [AXI B %s] %p", $time, tag, AXI_B_S);
                        break;
                     end
                  end
               end
            end
         end
      end
   endfunction
endclass

