cmake_minimum_required(VERSION 3.18)
project(adaptivenet-cpp-cuda LANGUAGES CXX CUDA)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CUDA_STANDARD 17)
set(CMAKE_CUDA_STANDARD_REQUIRED ON)

# Default to Turing (sm_75 — covers GTX 1660 / RTX 20-series); override via
#   cmake -DCMAKE_CUDA_ARCHITECTURES=86 ..
if(NOT CMAKE_CUDA_ARCHITECTURES)
  set(CMAKE_CUDA_ARCHITECTURES 75)
endif()

if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release)
endif()

function(adaptivenet_demo name source)
  add_executable(${name} ${source})
  target_compile_options(${name} PRIVATE
    $<$<COMPILE_LANGUAGE:CUDA>:-O3 --use_fast_math>
    $<$<COMPILE_LANGUAGE:CXX>:-O3 -Wall -Wextra>
  )
endfunction()

adaptivenet_demo(ising       src/main.cu)
adaptivenet_demo(gray-scott  src/gray-scott.cu)
adaptivenet_demo(brusselator src/brusselator.cu)
adaptivenet_demo(hopfield        src/hopfield.cu)
adaptivenet_demo(hopfield-modern src/hopfield-modern.cu)
adaptivenet_demo(nakao           src/nakao.cu)
adaptivenet_demo(lif             src/lif.cu)
adaptivenet_demo(avalanches      src/avalanches.cu)
adaptivenet_demo(adaptive-sis    src/adaptive-sis.cu)
adaptivenet_demo(voter           src/voter.cu)
adaptivenet_demo(pacheco-2006    src/pacheco-2006.cu)
