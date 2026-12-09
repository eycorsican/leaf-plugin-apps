// JNI glue: what dev.leaf.pluginlab.Leaf declares as native, on top of
// leaf-ffi's C API.

#include <jni.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "leaf.h"

JNIEXPORT jint JNICALL
Java_dev_leaf_pluginlab_Leaf_run(JNIEnv* env, jclass cls, jint rt_id, jstring conf) {
    (void)cls;
    const char* text = (*env)->GetStringUTFChars(env, conf, NULL);
    // Blocks until leaf stops; returns at once on a failed start.
    jint code = leaf_run_with_config_string((uint16_t)rt_id, text);
    (*env)->ReleaseStringUTFChars(env, conf, text);
    return code;
}

JNIEXPORT jboolean JNICALL
Java_dev_leaf_pluginlab_Leaf_shutdown(JNIEnv* env, jclass cls, jint rt_id) {
    (void)env;
    (void)cls;
    return leaf_shutdown((uint16_t)rt_id) ? JNI_TRUE : JNI_FALSE;
}

/* Collects what leaf_get_plugin_outbounds reports, one "tag\tstate\terror"
 * line per plugin outbound. */
struct outbounds {
    char* items[64];
    size_t count;
};

static void collect_outbound(const char* tag, int32_t state, const char* error, void* context) {
    struct outbounds* found = context;
    if (found->count >= sizeof(found->items) / sizeof(found->items[0])) {
        return;
    }
    const char* name = state == LEAF_PLUGIN_READY     ? "ready"
                       : state == LEAF_PLUGIN_LOADING ? "loading"
                                                      : "failed";
    size_t size = strlen(tag) + strlen(name) + (error ? strlen(error) : 0) + 3;
    char* line = malloc(size);
    if (line == NULL) {
        return;
    }
    snprintf(line, size, "%s\t%s\t%s", tag, name, error ? error : "");
    found->items[found->count++] = line;
}

/* Where each plugin outbound of a running instance stands; empty when the
 * instance is not running. */
JNIEXPORT jobjectArray JNICALL
Java_dev_leaf_pluginlab_Leaf_pluginOutbounds(JNIEnv* env, jclass cls, jint rt_id) {
    (void)cls;
    struct outbounds found = {0};
    leaf_get_plugin_outbounds((uint16_t)rt_id, &found, collect_outbound);
    jclass string = (*env)->FindClass(env, "java/lang/String");
    jobjectArray lines = (*env)->NewObjectArray(env, (jsize)found.count, string, NULL);
    for (size_t i = 0; i < found.count; i++) {
        jstring value = (*env)->NewStringUTF(env, found.items[i]);
        (*env)->SetObjectArrayElement(env, lines, (jsize)i, value);
        (*env)->DeleteLocalRef(env, value);
        free(found.items[i]);
    }
    return lines;
}
