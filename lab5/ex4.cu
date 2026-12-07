/*
 * check if the camera is detacted.
 * $ v4l2-ctl --list-devices
 */

/*
 * captures an image into a buffer and then views this buffer in a window.
 * $ nvcc ex1.cu -o ex1 -ljetson-utils
 * $ ./ex1 /dev/video0
 */

#include <jetson-utils/videoOutput.h>
#include <jetson-utils/videoSource.h>
#include <stdio.h>
#include <limits>
#include <stdint.h>
#include <stdlib.h>

#define hist_t int

enum Reduction_Mode {
SUM, MAX, MIN
};

__global__ void ReductionKernel(uchar4* input, int* output, const int SIZE_INPUT, const Reduction_Mode MODE) {
  extern __shared__ int sharedTable[];
  unsigned int tid = threadIdx.x;
  unsigned int start = 2 * blockIdx.x * blockDim.x;
  output[blockIdx.x] = 0;
  // depending on the mode, we operate differently.
  // hope the compiler will do the job smart ;)
  int _defaultValue = 0;
  if (MODE == Reduction_Mode::MAX) {
    // calling a constexpr __host__ function("min") from a __global__ function("ReductionKernel") is not allowed. The experimental flag '--expt-relaxed-constexpr' can be used to allow this.
    // _defaultValue = std::numeric_limits<int>::min();
    _defaultValue = 0;
  }
  else if (MODE == Reduction_Mode::MIN) {
    // calling a constexpr __host__ function("min") from a __global__ function("ReductionKernel") is not allowed. The experimental flag '--expt-relaxed-constexpr' can be used to allow this.
    // _defaultValue = std::numeric_limits<int>::max();
    _defaultValue = 500;
  }
  const int DEFAULT_VALUE = _defaultValue;
  
  // logic.
  // in case out of range, we give them a default value depending on the mode.
  // this part is just skipping memory write for the first loop.
  const int firstInput = start + tid >= SIZE_INPUT ? DEFAULT_VALUE : input[start + tid].x;
  const int secondInput = start + blockDim.x + tid >= SIZE_INPUT ? DEFAULT_VALUE : input[start + blockDim.x + tid].x;
  
  switch (MODE)
  {
    case SUM:
        sharedTable[tid] = firstInput + secondInput;
        break;
    case MAX:
        sharedTable[tid] = max(firstInput, secondInput);
        break;
    case MIN:
        sharedTable[tid] = min(firstInput, secondInput);
        break;
    default:
        break;
  }
  // the loop begin for the thread.
  for (unsigned int stride = blockDim.x / 2; stride > 0; stride >>= 1) {
    __syncthreads();
    if (tid >= stride) continue;
    if (tid >= SIZE_INPUT) continue;
    if (tid + stride >= SIZE_INPUT) continue;
    int& currentValue = sharedTable[tid];
    int& upcomingValue = sharedTable[tid + stride];

    // depending on the mode, we operate the data differently.
    // the warp divergence should be low? because all concurrent threads are running with the same mode!
    switch (MODE)
    {
    case SUM:
        atomicAdd(&currentValue, upcomingValue);
        break;
    case MAX:
        atomicMax(&currentValue, upcomingValue);
        break;
    case MIN:
        atomicMin(&currentValue, upcomingValue);
        break;
    default:
        break;
    }
  }
  __syncthreads();
  if (threadIdx.x == 0) {
    output[blockIdx.x] = sharedTable[0];
  } 
  __syncthreads();
  if (blockIdx.x != 0) return;
  for (int i = 1; i < blockDim.x; ++i) {
    switch (MODE)
    {
    case SUM:
        atomicAdd(output , output[i]);
        break;
    case MAX:
        atomicMax(output , output[i]);
        break;
    case MIN:
        atomicMin(output , output[i]);
        break;
    default:
        break;
    }
  }
}

/*///////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
/////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
/////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
* Lab 5 above.
/////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
/////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
*/

__global__ void plotHistogramKernel(uchar4* image, hist_t* histogram, int width,
                                    int height, int max_freq) {
  int index = blockIdx.x * blockDim.x + threadIdx.x;
  uchar4 white_pixel = make_uchar4(255, 255, 255, 255);
  // uchar4 black_pixel = make_uchar4(0, 0, 0, 255);

  if (index < 256) {
    int freq = histogram[index] * 256 / max_freq;
    for (int i = 0; i < 256; i++) {
      int row = height - i - 1;
      uchar4 black_pixel = image[row * width + 2 * index];
      black_pixel.x /= 2;
      black_pixel.y /= 2;
      black_pixel.z /= 2;
      if (i <= freq) {
        image[row * width + 2 * index] = white_pixel;
        image[row * width + 2 * index + 1] = white_pixel;
      } else {
        image[row * width + 2 * index] = black_pixel;
        image[row * width + 2 * index + 1] = black_pixel;
      }
    }
  }
}

__global__ void calcHistogramKernel(uchar4* gray, hist_t* array, int width,
                                    int height) {
  __shared__ hist_t histo_local[256];

  const int x = threadIdx.x + blockDim.x * blockIdx.x;
  const int y = threadIdx.y + blockDim.y * blockIdx.y;
  const int thread_index = threadIdx.x + blockDim.x * threadIdx.y;
  if (x >= width || y >= height) return;

  // let the first 256 threads to clear to the global array.
  if (thread_index < 256) {
    histo_local[thread_index] = 0;
  }
  __syncthreads();

  const int x_stride = blockDim.x * gridDim.x;
  const int y_stride = blockDim.y * gridDim.y;
  for (int row = x; row < width; row += x_stride) {
    for (int column = y; column < height; column += y_stride) {
      const int index = row + column * x_stride;
      const int gray_value = gray[index].x;
      atomicAdd(histo_local + gray_value, 1);
    }
  }
  __syncthreads();

  // let the first 256 threads to write to the global array.
  if (thread_index < 256) {
    // array[thread_index] = histo_local[thread_index];
    atomicAdd(array + thread_index, histo_local[thread_index]);
  }
}

__device__ void helper(uchar4* image, uchar4* grayscaled, size_t index) {
  const float r = static_cast<float>(image[index].x) * 0.299f;
  const float g = static_cast<float>(image[index].y) * 0.587f;
  const float b = static_cast<float>(image[index].z) * 0.114f;
  const unsigned char gray = static_cast<unsigned char>(r + g + b);

  uchar4& cur = grayscaled[index];
  cur.x = cur.y = cur.z = gray;

  // alpha here.
  cur.w = 128;
}

__global__ void rgb2grayKernel(uchar4* image, uchar4* grayscaled, int width,
                               int height) {
  const int x = threadIdx.x + blockDim.x * blockIdx.x;
  const int y = threadIdx.y + blockDim.y * blockIdx.y;
  if (x >= width || y >= height) return;

  const int index = x + y * width;
  helper(image, grayscaled, index);
}

int main(int argc, char** argv) {
  int* _sum, *_max, *_min; 
  {
    const int numElements = 1280 * 720;
    const int threadsPerBlock = 32 * 8;
    // const int threadsPerBlock = 512;
    const int blocksPerGrid = (numElements + threadsPerBlock * 2 - 1) / (threadsPerBlock * 2);
        cudaMalloc(&_sum, blocksPerGrid * sizeof(int));
        cudaMalloc(&_max, blocksPerGrid * sizeof(int));
        cudaMalloc(&_min, blocksPerGrid * sizeof(int));
  }

      
  uchar4 *grayscaled = new uchar4[1280 * 720], *grayscaled_gpu;
  cudaHostAlloc(&grayscaled, 1280 * 720 * sizeof(uchar4), cudaHostAllocMapped);
  cudaHostGetDevicePointer(&grayscaled_gpu, grayscaled, 0);

  // create input/output streams
  videoSource* input = videoSource::Create(argc, argv, ARG_POSITION(0));
  // videoOutput* output = videoOutput::Create(argc, argv, ARG_POSITION(1));
  videoOutput* output_gray = videoOutput::Create("display://0");
  if (!input) return 0;

  /////////////////////////////////////////////////////////////////////
  /////////////////////////////////////////////////////////////////////
  /////////////////////////////////////////////////////////////////////
  /////////////////////////////////////////////////////////////////////
  /////////////////////////////////////////////////////////////////////
  // lab4 initialize:
  hist_t *array = new hist_t[256], *g_array;
  // cudaHostAlloc(&array, 256 * sizeof(hist_t), cudaHostAllocMapped);
  // cudaHostGetDevicePointer(&g_array, array, 0);
  cudaMalloc(&g_array, 256 * sizeof(hist_t));

  /////////////////////////////////////////////////////////////////////
  /////////////////////////////////////////////////////////////////////
  /////////////////////////////////////////////////////////////////////
  /////////////////////////////////////////////////////////////////////
  /////////////////////////////////////////////////////////////////////

  // capture/display loop
  while (true) {
    uchar4* image = NULL;  // can be uchar3, uchar4, float3, float4
    int status = 0;        // see videoSource::Status
    if (!input->Capture(&image, 1000, &status))  // 1000ms timeout (default)
    {
      if (status == videoSource::TIMEOUT) continue;
      break;  // EOS
    }
    if (output_gray != NULL) {
      // Launch the kernel
      {
        const dim3 gridsize = {40, 90};
        const dim3 blocksize = {32, 8};
        rgb2grayKernel<<<gridsize, blocksize>>>(
            image, grayscaled_gpu, input->GetWidth(), input->GetHeight());
        cudaDeviceSynchronize();
      }

      /////////////////////////////////////////////////////////////////////
      /////////////////////////////////////////////////////////////////////
      /////////////////////////////////////////////////////////////////////
      /////////////////////////////////////////////////////////////////////
      /////////////////////////////////////////////////////////////////////
      // lab4 here:
      cudaMemset((void*)g_array, 0, 256 * sizeof(hist_t));
      {
        // const dim3 gridsize = {40, 90};      // 133 840 ns
        // const dim3 gridsize = {16, 24};      //  66 088 ns
        // const dim3 gridsize = {6, 8};        //  66 946 ns
        // const dim3 gridsize = {4, 6};        // 116 579 ns
        // const dim3 blocksize = {32, 32};
        const dim3 gridsize = {16, 24};      //  66 088 ns
        const dim3 blocksize = {32, 8};
        calcHistogramKernel<<<gridsize, blocksize>>>(
            grayscaled_gpu, g_array, input->GetWidth(), input->GetHeight());
        cudaDeviceSynchronize();
        cudaMemcpy(array, g_array, 256 * sizeof(hist_t),
                   cudaMemcpyDeviceToHost);
      }

      // print result.
      int prevlab = 0;
       for (int i = 0; i < 256; ++i) {
        prevlab += array[i];
       }
      {
        const int numElements = 1280 * 720;
        const int threadsPerBlock = 32 * 8;
        // const int threadsPerBlock = 512;
        const int blocksPerGrid = (numElements + threadsPerBlock * 2 - 1) / (threadsPerBlock * 2);
        const int smemSize = threadsPerBlock * sizeof(int);
        ReductionKernel<<<blocksPerGrid, threadsPerBlock, smemSize>>>(grayscaled_gpu, _sum, numElements, Reduction_Mode::SUM);
        ReductionKernel<<<blocksPerGrid, threadsPerBlock, smemSize>>>(grayscaled_gpu, _max, numElements, Reduction_Mode::MAX);
        ReductionKernel<<<blocksPerGrid, threadsPerBlock, smemSize>>>(grayscaled_gpu, _min, numElements, Reduction_Mode::MIN);
        cudaDeviceSynchronize();
      }
      int sum = -1;
      int max = -1;
      int min = -1;
      cudaMemcpy(&sum, _sum, 4u, cudaMemcpyDeviceToHost);
      cudaMemcpy(&max, _max, 4u, cudaMemcpyDeviceToHost);
      cudaMemcpy(&min, _min, 4u, cudaMemcpyDeviceToHost);
      char str[256];
      sprintf(str, "prevlab(%d) sum(%d) max(%d) mean(%d) min(%d)",prevlab, sum, max, sum / (1280 * 720), min);
      output_gray->SetStatus(str);

      // graph:
      {
        plotHistogramKernel<<<256, 1>>>(grayscaled_gpu, g_array,
                                        input->GetWidth(), input->GetHeight(),
                                        20000);
      }
      /////////////////////////////////////////////////////////////////////
      /////////////////////////////////////////////////////////////////////
      /////////////////////////////////////////////////////////////////////
      /////////////////////////////////////////////////////////////////////
      /////////////////////////////////////////////////////////////////////

      // output->Render(image, input->GetWidth(), input->GetHeight());
      output_gray->Render(grayscaled_gpu, input->GetWidth(),
                          input->GetHeight());
      // Update status bar
      if (!output_gray->IsStreaming())  // check if the
                                        // user quit
        break;
    }
  }
  cudaFreeHost(grayscaled);
  cudaFreeHost(g_array);
}
