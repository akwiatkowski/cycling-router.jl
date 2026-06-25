# Metal GPU backend for the scenic-field kernels (Apple Silicon).
#
# Loaded automatically by Julia ONLY when Metal.jl is available in the environment (it is a
# weakdep). Its sole job is to flip the active backend Ref to Metal's KernelAbstractions backend
# so `gpu_backend()` returns it — the kernels themselves live in `src/gpu_fields.jl` and are
# backend-agnostic. On any machine without Metal, the package runs the same kernels on the CPU.
module CyclingRouterMetalExt

using CyclingRouter
using Metal

function __init__()
    CyclingRouter._GPU_BACKEND[] = Metal.MetalBackend()
    @debug "CyclingRouter: Metal GPU backend activated"
end

end
