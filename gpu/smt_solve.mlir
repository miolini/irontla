// =============================================================================
// IronTLA Portable MLIR GPU SAT/SMT Parallel Portfolio Kernel (gpu/smt_solve.mlir)
// =============================================================================
// Portable across Vulkan 1.1+ / MoltenVK (SPIR-V), NVIDIA CUDA (NVPTX), and
// AMD ROCm (ROCDL) via LLVM/MLIR 23+.
//
// Dispatches 65,536 parallel GPU threads (256 workgroups x 256 invocations).
// Each thread runs focused WalkSAT local search seeded by its global thread ID,
// respecting all level-0 unit-propagated fixed variables (%fixed[v] >= 0).
// The first thread to satisfy all clauses atomically claims %res[0] = 1 and
// writes its complete witness assignment to %res[1..nvars].
// =============================================================================
module attributes {
  gpu.container_module,
  spirv.target_env = #spirv.target_env<
    #spirv.vce<v1.3, [Shader, Int64], [SPV_KHR_storage_buffer_storage_class]>,
    #spirv.resource_limits<max_compute_workgroup_invocations = 256, max_compute_workgroup_size = [256, 1, 1]>>
} {
  gpu.module @irontla_kernels {
    gpu.func @smt_solve(
      %cnf: memref<?xi32>,
      %fixed: memref<?xi32>,
      %asgn: memref<?xi32>,
      %res: memref<?xi32>
    ) kernel attributes {
      gpu.known_block_size = array<i32: 256, 1, 1>,
      spirv.entry_point_abi = #spirv.entry_point_abi<workgroup_size = [256, 1, 1]>
    } {
      %c0 = arith.constant 0 : index
      %c1 = arith.constant 1 : index
      %c2 = arith.constant 2 : index
      %c3 = arith.constant 3 : index
      %c256 = arith.constant 256 : index
      %c128 = arith.constant 128 : index
      %ci0 = arith.constant 0 : i32
      %ci1 = arith.constant 1 : i32
      %ci13 = arith.constant 13 : i32
      %ci17 = arith.constant 17 : i32
      %ci5 = arith.constant 5 : i32
      %cmul = arith.constant -1640531527 : i32
      %cxor = arith.constant -1640531527 : i32

      %bid = gpu.block_id x
      %tid = gpu.thread_id x
      %g0 = arith.muli %bid, %c256 : index
      %gid_idx = arith.addi %g0, %tid : index
      %gid32 = arith.index_cast %gid_idx : index to i32

      %nvars32 = memref.load %cnf[%c0] : memref<?xi32>
      %cnf_len32 = memref.load %cnf[%c2] : memref<?xi32>
      %nvars = arith.index_cast %nvars32 : i32 to index
      %nvars1 = arith.addi %nvars, %c1 : index
      %cnf_len = arith.index_cast %cnf_len32 : i32 to index
      %base = arith.muli %gid_idx, %nvars1 : index

      %s0_0 = arith.addi %gid32, %ci1 : i32
      %s0_1 = arith.muli %s0_0, %cmul : i32
      %s0 = arith.xori %s0_1, %cxor : i32

      // Initialize thread-private candidate assignment respecting fixed level-0 literals
      %seed_after_init = scf.for %v = %c1 to %nvars1 step %c1 iter_args(%st = %s0) -> (i32) {
        %fx = memref.load %fixed[%v] : memref<?xi32>
        %is_fx = arith.cmpi sge, %fx, %ci0 : i32
        %x1 = arith.shli %st, %ci13 : i32
        %x2 = arith.xori %st, %x1 : i32
        %x3 = arith.shrui %x2, %ci17 : i32
        %x4 = arith.xori %x2, %x3 : i32
        %x5 = arith.shli %x4, %ci5 : i32
        %nst = arith.xori %x4, %x5 : i32
        %rbit = arith.andi %nst, %ci1 : i32
        %val = arith.select %is_fx, %fx, %rbit : i32
        %av_idx = arith.addi %base, %v : index
        memref.store %val, %asgn[%av_idx] : memref<?xi32>
        scf.yield %nst : i32
      }

      // Parallel WalkSAT local search across 65,536 GPU threads
      %final_seed = scf.for %rnd = %c0 to %c128 step %c1 iter_args(%rs = %seed_after_init) -> (i32) {
        %already = memref.load %res[%c0] : memref<?xi32>
        %done_glob = arith.cmpi ne, %already, %ci0 : i32
        %rs_out = scf.if %done_glob -> (i32) {
          scf.yield %rs : i32
        } else {
          %scan:4 = scf.while (%pos = %c3, %unsat = %ci0, %boff = %c0, %blen = %c0) : (index, i32, index, index) -> (index, i32, index, index) {
            %more = arith.cmpi slt, %pos, %cnf_len : index
            scf.condition(%more) %pos, %unsat, %boff, %blen : index, i32, index, index
          } do {
          ^bb0(%p: index, %u: i32, %bo: index, %bl: index):
            %cl32 = memref.load %cnf[%p] : memref<?xi32>
            %cl = arith.index_cast %cl32 : i32 to index
            %p1 = arith.addi %p, %c1 : index
            %pend = arith.addi %p1, %cl : index
            %sat_cl = scf.for %j = %p1 to %pend step %c1 iter_args(%ok = %ci0) -> (i32) {
              %lit = memref.load %cnf[%j] : memref<?xi32>
              %var32 = arith.shrui %lit, %ci1 : i32
              %pol = arith.andi %lit, %ci1 : i32
              %var_i = arith.index_cast %var32 : i32 to index
              %vi_idx = arith.addi %base, %var_i : index
              %av = memref.load %asgn[%vi_idx] : memref<?xi32>
              %want = arith.xori %pol, %ci1 : i32
              %hit = arith.cmpi eq, %av, %want : i32
              %hit32 = arith.extui %hit : i1 to i32
              %nok = arith.ori %ok, %hit32 : i32
              scf.yield %nok : i32
            }
            %is_un = arith.cmpi eq, %sat_cl, %ci0 : i32
            %u1 = arith.addi %u, %ci1 : i32
            %nu = arith.select %is_un, %u1, %u : i32
            %nbo = arith.select %is_un, %p1, %bo : index
            %nbl = arith.select %is_un, %cl, %bl : index
            scf.yield %pend, %nu, %nbo, %nbl : index, i32, index, index
          }
          %is_sat = arith.cmpi eq, %scan#1, %ci0 : i32
          %rs_next = scf.if %is_sat -> (i32) {
            %prev = memref.atomic_rmw maxs %ci1, %res[%c0] : (i32, memref<?xi32>) -> i32
            %won = arith.cmpi eq, %prev, %ci0 : i32
            scf.if %won {
              scf.for %v2 = %c1 to %nvars1 step %c1 {
                %v2_idx = arith.addi %base, %v2 : index
                %av2 = memref.load %asgn[%v2_idx] : memref<?xi32>
                memref.store %av2, %res[%v2] : memref<?xi32>
              }
            }
            scf.yield %rs : i32
          } else {
            %y1 = arith.shli %rs, %ci13 : i32
            %y2 = arith.xori %rs, %y1 : i32
            %y3 = arith.shrui %y2, %ci17 : i32
            %y4 = arith.xori %y2, %y3 : i32
            %y5 = arith.shli %y4, %ci5 : i32
            %nrs = arith.xori %y4, %y5 : i32
            %bl32 = arith.index_cast %scan#3 : index to i32
            %has_bl = arith.cmpi sgt, %bl32, %ci0 : i32
            scf.if %has_bl {
              %pick32 = arith.remui %nrs, %bl32 : i32
              %pick = arith.index_cast %pick32 : i32 to index
              %lpos = arith.addi %scan#2, %pick : index
              %flit = memref.load %cnf[%lpos] : memref<?xi32>
              %fv32 = arith.shrui %flit, %ci1 : i32
              %fv = arith.index_cast %fv32 : i32 to index
              %ffx = memref.load %fixed[%fv] : memref<?xi32>
              %can_flip = arith.cmpi slt, %ffx, %ci0 : i32
              scf.if %can_flip {
                %fv_idx = arith.addi %base, %fv : index
                %oldv = memref.load %asgn[%fv_idx] : memref<?xi32>
                %newv = arith.xori %oldv, %ci1 : i32
                memref.store %newv, %asgn[%fv_idx] : memref<?xi32>
              }
            }
            scf.yield %nrs : i32
          }
          scf.yield %rs_next : i32
        }
        scf.yield %rs_out : i32
      }
      gpu.return
    }
  }
}
