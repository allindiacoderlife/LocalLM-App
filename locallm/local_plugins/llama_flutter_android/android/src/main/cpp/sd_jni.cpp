#include <jni.h>
#include <android/log.h>
#include <mutex>
#include <string>
#include "stable-diffusion.h"

#define STB_IMAGE_WRITE_IMPLEMENTATION
#include "stb_image_write.h"

#define SD_TAG "StableDiffusionJNI"
#define SD_LOGI(...) __android_log_print(ANDROID_LOG_INFO, SD_TAG, __VA_ARGS__)
#define SD_LOGE(...) __android_log_print(ANDROID_LOG_ERROR, SD_TAG, __VA_ARGS__)

static std::mutex g_sd_mutex;
static sd_ctx_t* g_sd_ctx = nullptr;

static jstring make_jstring(JNIEnv* env, const char* str) {
    return env->NewStringUTF(str ? str : "Unknown error");
}

extern "C" {

JNIEXPORT jstring JNICALL
Java_com_write4me_llama_1flutter_1android_LlamaFlutterAndroidPlugin_nativeSdLoadModel(
    JNIEnv* env,
    jobject /* thiz */,
    jstring jModelPath,
    jint nThreads
) {
    const char* modelPath = env->GetStringUTFChars(jModelPath, nullptr);
    if (!modelPath) {
        return make_jstring(env, "Invalid model path");
    }

    std::lock_guard<std::mutex> lock(g_sd_mutex);
    if (g_sd_ctx != nullptr) {
        sd_ctx_free(g_sd_ctx);
        g_sd_ctx = nullptr;
    }

    sd_ctx_opt_t* opt = sd_ctx_opt_create();
    if (!opt) {
        env->ReleaseStringUTFChars(jModelPath, modelPath);
        return make_jstring(env, "Failed to allocate sd_ctx_opt");
    }

    sd_status_t status = sd_opt_set_string(opt, "model_path", modelPath);
    if (status == SD_STATUS_OK && nThreads > 0) {
        status = sd_opt_set_int(opt, "n_threads", (int64_t)nThreads);
    }
    if (status == SD_STATUS_OK) {
        // Use mmap + flash attention / memory-friendly defaults for mobile
        sd_opt_set_bool(opt, "enable_mmap", true);
        sd_opt_set_bool(opt, "vae_tiling", true);
    }

    if (status == SD_STATUS_OK) {
        status = sd_ctx_create(opt, &g_sd_ctx);
    }

    sd_opt_free(opt);
    env->ReleaseStringUTFChars(jModelPath, modelPath);

    if (status != SD_STATUS_OK || g_sd_ctx == nullptr) {
        const char* err = sd_get_last_error();
        SD_LOGE("sd_ctx_create failed: %s", err ? err : "unknown");
        return make_jstring(env, err ? err : "Failed to load Stable Diffusion model");
    }

    SD_LOGI("Loaded Stable Diffusion model successfully");
    return nullptr;
}

JNIEXPORT jstring JNICALL
Java_com_write4me_llama_1flutter_1android_LlamaFlutterAndroidPlugin_nativeSdGenerateImage(
    JNIEnv* env,
    jobject /* thiz */,
    jstring jPrompt,
    jstring jNegativePrompt,
    jstring jOutputPath,
    jint width,
    jint height,
    jint steps,
    jlong seed,
    jdouble cfgScale
) {
    std::lock_guard<std::mutex> lock(g_sd_mutex);
    if (g_sd_ctx == nullptr) {
        return make_jstring(env, "No Stable Diffusion model loaded");
    }

    const char* prompt = env->GetStringUTFChars(jPrompt, nullptr);
    const char* negPrompt = jNegativePrompt ? env->GetStringUTFChars(jNegativePrompt, nullptr) : nullptr;
    const char* outputPath = env->GetStringUTFChars(jOutputPath, nullptr);

    sd_img_gen_opt_t* imgOpt = sd_img_gen_opt_create();
    if (!imgOpt) {
        if (prompt) env->ReleaseStringUTFChars(jPrompt, prompt);
        if (negPrompt) env->ReleaseStringUTFChars(jNegativePrompt, negPrompt);
        if (outputPath) env->ReleaseStringUTFChars(jOutputPath, outputPath);
        return make_jstring(env, "Failed to allocate sd_img_gen_opt");
    }

    sd_status_t status = sd_opt_set_string(imgOpt, "prompt", prompt ? prompt : "");
    if (status == SD_STATUS_OK && negPrompt && negPrompt[0] != '\0') {
        status = sd_opt_set_string(imgOpt, "negative_prompt", negPrompt);
    }
    if (status == SD_STATUS_OK) {
        status = sd_opt_set_int(imgOpt, "width", (int64_t)width);
    }
    if (status == SD_STATUS_OK) {
        status = sd_opt_set_int(imgOpt, "height", (int64_t)height);
    }
    if (status == SD_STATUS_OK) {
        status = sd_opt_set_int(imgOpt, "sample.steps", (int64_t)steps);
    }
    if (status == SD_STATUS_OK) {
        status = sd_opt_set_int(imgOpt, "seed", (int64_t)seed);
    }
    if (status == SD_STATUS_OK && cfgScale > 0.0) {
        sd_opt_set_float(imgOpt, "guidance.txt_cfg", (double)cfgScale);
    }

    sd_result_t* result = nullptr;
    if (status == SD_STATUS_OK) {
        status = sd_generate_image(g_sd_ctx, imgOpt, &result);
    }
    sd_opt_free(imgOpt);

    if (prompt) env->ReleaseStringUTFChars(jPrompt, prompt);
    if (negPrompt) env->ReleaseStringUTFChars(jNegativePrompt, negPrompt);

    if (status != SD_STATUS_OK || result == nullptr || sd_result_get_image_count(result) == 0) {
        const char* err = sd_get_last_error();
        if (result) sd_result_free(result);
        if (outputPath) env->ReleaseStringUTFChars(jOutputPath, outputPath);
        SD_LOGE("sd_generate_image failed: %s", err ? err : "unknown");
        return make_jstring(env, err ? err : "Image generation failed");
    }

    const sd_tensor_t* imgTensor = sd_result_get_image(result, 0);
    if (!imgTensor) {
        sd_result_free(result);
        if (outputPath) env->ReleaseStringUTFChars(jOutputPath, outputPath);
        return make_jstring(env, "Result image tensor was null");
    }

    // Tensor shape is [channels, width, height]
    int channels = (int)sd_tensor_dim(imgTensor, 0);
    int imgW = (int)sd_tensor_dim(imgTensor, 1);
    int imgH = (int)sd_tensor_dim(imgTensor, 2);
    const void* pixels = sd_tensor_data(imgTensor);

    int ok = 0;
    if (pixels && imgW > 0 && imgH > 0 && channels > 0 && outputPath) {
        ok = stbi_write_png(outputPath, imgW, imgH, channels, pixels, imgW * channels);
    }

    sd_result_free(result);
    if (outputPath) env->ReleaseStringUTFChars(jOutputPath, outputPath);

    if (!ok) {
        return make_jstring(env, "Failed to write generated PNG to disk");
    }

    SD_LOGI("Generated image %dx%d (%d ch)", imgW, imgH, channels);
    return nullptr;
}

JNIEXPORT void JNICALL
Java_com_write4me_llama_1flutter_1android_LlamaFlutterAndroidPlugin_nativeSdStop(
    JNIEnv* /* env */,
    jobject /* thiz */
) {
    if (g_sd_ctx != nullptr) {
        sd_cancel_generation(g_sd_ctx, SD_CANCEL_ALL);
    }
}

JNIEXPORT void JNICALL
Java_com_write4me_llama_1flutter_1android_LlamaFlutterAndroidPlugin_nativeSdFreeModel(
    JNIEnv* /* env */,
    jobject /* thiz */
) {
    std::lock_guard<std::mutex> lock(g_sd_mutex);
    if (g_sd_ctx != nullptr) {
        sd_ctx_free(g_sd_ctx);
        g_sd_ctx = nullptr;
    }
}

} // extern "C"
