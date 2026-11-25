// SPDX-License-Identifier: Apache-2.0
// AF_VSOCK accept adapted from Avo guest/bridge-agent (Apache-2.0).
#include <errno.h>
#include <jni.h>
#include <sys/socket.h>
#include <unistd.h>
#include <linux/vm_sockets.h>

JNIEXPORT jint JNICALL Java_miko_guest_GuestHelper_acceptHost(
        JNIEnv *env, jclass type, jint listener) {
    (void)env;
    (void)type;
    for (;;) {
        struct sockaddr_vm peer = {0};
        socklen_t size = sizeof(peer);
        int client = accept4(listener, (struct sockaddr *)&peer, &size, SOCK_CLOEXEC);
        if (client < 0) {
            if (errno == EINTR) continue;
            return -errno;
        }
        if (peer.svm_family == AF_VSOCK && peer.svm_cid == VMADDR_CID_HOST) return client;
        close(client);
    }
}
