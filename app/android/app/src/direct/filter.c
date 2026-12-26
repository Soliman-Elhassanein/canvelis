#include <dlfcn.h>
#include <jni.h>
#include <stdbool.h>
#include <stdint.h>

static bool (*check)(uint8_t, const char*, const char*, const char*, const char*, const char*);
static void (*css)(uint8_t, const char*, void (*)(const uint8_t*, size_t, void*), void*);

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM* vm, void* reserved) {
    void* core = dlopen("libcanvelis_core.so", RTLD_NOW | RTLD_LOCAL);
    if (!core) return JNI_ERR;
    check = dlsym(core, "web_blocking_check");
    css = dlsym(core, "web_blocking_css");
    return check && css ? JNI_VERSION_1_6 : JNI_ERR;
}

JNIEXPORT jboolean JNICALL Java_com_canvelis_canvelis_WebFilter_blocked(
    JNIEnv* env, jclass type, jint mask, jstring url, jstring source, jstring top, jstring kind, jstring method
) {
    jstring args[] = {url, source, top, kind, method};
    const char* text[5];
    int count = 0;
    while (count < 5) {
        text[count] = (*env)->GetStringUTFChars(env, args[count], NULL);
        if (!text[count]) break;
        count++;
    }
    bool result = count == 5 && check(mask, text[0], text[1], text[2], text[3], text[4]);
    while (count > 0) {
        count--;
        (*env)->ReleaseStringUTFChars(env, args[count], text[count]);
    }
    return result;
}

struct Sheet {
    JNIEnv* env;
    jbyteArray bytes;
};

static void receive(const uint8_t* data, size_t size, void* context) {
    struct Sheet* sheet = context;
    JNIEnv* env = sheet->env;
    sheet->bytes = (*env)->NewByteArray(env, size);
    if (sheet->bytes) (*env)->SetByteArrayRegion(env, sheet->bytes, 0, size, (const jbyte*)data);
}

JNIEXPORT jbyteArray JNICALL Java_com_canvelis_canvelis_WebFilter_sheet(
    JNIEnv* env, jclass type, jint mask, jstring url
) {
    const char* text = (*env)->GetStringUTFChars(env, url, NULL);
    if (!text) return NULL;
    struct Sheet sheet = {env, NULL};
    css(mask, text, receive, &sheet);
    (*env)->ReleaseStringUTFChars(env, url, text);
    return sheet.bytes;
}
