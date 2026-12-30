// One address space per lock. Only the input thread touches XKB. A PAM
// transaction borrows the locked page exclusively until its thread joins.
#define _GNU_SOURCE
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <pwd.h>
#include <security/pam_appl.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <sys/eventfd.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#ifdef SNOW_LOCK_TERMINAL
#ifdef SNOW_LOCK_TEST
#error "The local terminal trial must never use the synthetic PAM service"
#endif
#include <bsd/readpassphrase.h>
#else
#include <xkbcommon/xkbcommon.h>
#endif

// The terminal and graphical client always select the same service.
#define SNOW_LOCK_SERVICE "snowman-lock"

// One extra byte lets the terminal detect an overlong response before PAM.
enum { secret_size = PAM_MAX_RESP_SIZE + 1 };
static char *secret;
static const char *directory;

#ifndef SNOW_LOCK_TERMINAL
static struct xkb_state *keyboard;
static size_t length;
static bool overflow, running, accepted;
static int completion = -1;
static pthread_t worker;
#endif

static bool service_available(void) {
    // Require an explicit service. Never intentionally fall through to "other".
    struct stat st;
    char path[4096];
    int n = snprintf(path, sizeof path, "%s/" SNOW_LOCK_SERVICE, directory);
    if (n < 0 || (size_t)n >= sizeof path || lstat(path, &st) != 0 || !S_ISREG(st.st_mode) ||
        !st.st_size || access(path, R_OK) != 0)
        return false;
#ifndef SNOW_LOCK_TEST
    if (st.st_uid != 0 || (st.st_mode & 022) != 0)
        return false;
#endif
    return true;
}

bool snow_auth_init(const char *fixture_directory) {
    if (getuid() == 0 || geteuid() != getuid() || prctl(PR_SET_DUMPABLE, 0, 0, 0, 0) != 0)
        return false;
#ifdef SNOW_LOCK_TEST
    if (!fixture_directory || fixture_directory[0] != '/')
        return false;
    directory = fixture_directory;
#else
    if (fixture_directory)
        return false;
    directory = "/etc/pam.d";
#endif
    if (!service_available())
        return false;
#ifndef SNOW_LOCK_TERMINAL
    completion = eventfd(0, EFD_CLOEXEC);
    if (completion < 0)
        return false;
#endif
    secret = mmap(NULL, secret_size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    return secret != MAP_FAILED && mlock(secret, secret_size) == 0 &&
           madvise(secret, secret_size, MADV_DONTDUMP) == 0;
}

#ifndef SNOW_LOCK_TERMINAL
void snow_auth_clear(void) {
    if (running)
        return;
    explicit_bzero(secret, secret_size);
    length = 0;
    overflow = false;
}

void snow_auth_finish(void) {
    if (running)
        pthread_join(worker, NULL);
    running = false;
    snow_auth_clear();
    munmap(secret, secret_size);
    close(completion);
    xkb_state_unref(keyboard);
}

bool snow_auth_keymap(int fd, uint32_t size) {
    xkb_state_unref(keyboard);
    keyboard = NULL;
    struct stat st;
    if (size < 2 || size > 4 * 1024 * 1024 || fstat(fd, &st) != 0 || st.st_size < size)
        return false;
    const char *text = mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (text == MAP_FAILED)
        return false;
    struct xkb_context *ctx = xkb_context_new(XKB_CONTEXT_NO_ENVIRONMENT_NAMES);
    if (ctx && text[size - 1] == '\0') {
        struct xkb_keymap *map = xkb_keymap_new_from_buffer(ctx, text, size - 1, XKB_KEYMAP_FORMAT_TEXT_V1,
                                                            XKB_KEYMAP_COMPILE_NO_FLAGS);
        if (map)
            keyboard = xkb_state_new(map);
        xkb_keymap_unref(map);
    }
    xkb_context_unref(ctx);
    munmap((void *)text, size);
    return keyboard != NULL;
}

void snow_auth_modifiers(uint32_t depressed, uint32_t latched, uint32_t locked, uint32_t group) {
    if (keyboard)
        xkb_state_update_mask(keyboard, depressed, latched, locked, 0, 0, group);
}

// Return only empty, occupied, or invalid. Neither characters nor length
// cross the renderer boundary. Overflow invalidates the whole attempt.
int snow_auth_key(uint32_t code) {
    if (!keyboard || running || overflow || code > UINT32_MAX - 8)
        return -1;
    const xkb_keycode_t key = code + 8;
    if (xkb_state_key_get_one_sym(keyboard, key) == XKB_KEY_BackSpace) {
        if (length) {
            size_t end = length;
            while (--length && ((unsigned char)secret[length] & 0xc0) == 0x80) {
            }
            explicit_bzero(secret + length, end - length);
        }
    } else {
        char bytes[8] = {0};
        int n = xkb_state_key_get_utf8(keyboard, key, bytes, sizeof bytes);
        if (n > 0 && (unsigned char)bytes[0] >= 32 && bytes[0] != 127) {
            if ((size_t)n >= sizeof bytes || length + n >= PAM_MAX_RESP_SIZE) {
                snow_auth_clear();
                overflow = true;
            } else {
                memcpy(secret + length, bytes, n);
                length += n;
            }
        }
        explicit_bzero(bytes, sizeof bytes);
    }
    return overflow ? -1 : length != 0;
}

#endif

struct conversation {
    bool prompted, refused;
};

static int converse(int count, const struct pam_message **messages, struct pam_response **responses,
                    void *data) {
    struct conversation *state = data;
    if (!responses || !messages || count < 1 || count > PAM_MAX_NUM_MSG)
        goto refuse;
    *responses = NULL;
    int prompt = -1;
    for (int i = 0; i < count; ++i) {
        if (!messages[i])
            goto refuse;
        switch (messages[i]->msg_style) {
        case PAM_PROMPT_ECHO_OFF:
            if (state->prompted || prompt >= 0)
                goto refuse;
            prompt = i;
            break;
        case PAM_TEXT_INFO:
        case PAM_ERROR_MSG:
            break;
        default:
            goto refuse;
        }
    }
    struct pam_response *reply = calloc((size_t)count, sizeof *reply);
    if (!reply)
        goto refuse;
    if (prompt >= 0) {
        reply[prompt].resp = strdup(secret);
        if (!reply[prompt].resp) {
            free(reply);
            goto refuse;
        }
        state->prompted = true;
        explicit_bzero(secret, secret_size);
    }
    *responses = reply;
    return PAM_SUCCESS;
refuse:
    state->refused = true;
    return PAM_CONV_ERR;
}

static bool same_user(pam_handle_t *handle, const char *user) {
    const void *actual = NULL;
    return pam_get_item(handle, PAM_USER, &actual) == PAM_SUCCESS && actual && strcmp(user, actual) == 0;
}

static bool authenticate(void) {
    if (!service_available())
        return false;
    struct passwd entry, *result = NULL;
    char buffer[16384];
    if (getpwuid_r(getuid(), &entry, buffer, sizeof buffer, &result) || !result || entry.pw_uid != getuid() ||
        !entry.pw_name || !*entry.pw_name)
        return false;
    struct conversation state = {0};
    const struct pam_conv conv = {converse, &state};
    pam_handle_t *pamh = NULL;
    if (pam_start_confdir(SNOW_LOCK_SERVICE, entry.pw_name, &conv, directory, &pamh) != PAM_SUCCESS)
        return false;
    int status = pam_authenticate(pamh, PAM_DISALLOW_NULL_AUTHTOK);
    if (status == PAM_SUCCESS && (!state.prompted || state.refused || !same_user(pamh, entry.pw_name)))
        status = PAM_AUTH_ERR;
    if (status == PAM_SUCCESS)
        status = pam_acct_mgmt(pamh, PAM_DISALLOW_NULL_AUTHTOK);
    if (status == PAM_SUCCESS && (state.refused || !same_user(pamh, entry.pw_name)))
        status = PAM_AUTH_ERR;
    return pam_end(pamh, status) == PAM_SUCCESS && status == PAM_SUCCESS;
}

#ifdef SNOW_LOCK_TERMINAL
// One interactive transaction for the real UID. The terminal library
// restores echo before PAM runs. No pipe, argv or environment input.
int snow_auth_trial(void) {
    if (getegid() != getgid() || !snow_auth_init(NULL))
        return 3;

    int result = 2;
    if (readpassphrase("Snowman PAM trial (" SNOW_LOCK_SERVICE ") - local password, Enter alone cancels: ",
                       secret, secret_size, RPP_REQUIRE_TTY | RPP_ECHO_OFF) &&
        secret[0] && strlen(secret) < PAM_MAX_RESP_SIZE)
        result = authenticate() ? 0 : 1;
    explicit_bzero(secret, secret_size);
    munmap(secret, secret_size);
    return result;
}
#else
static void *verify(void *unused) {
    (void)unused;
    accepted = authenticate();
    explicit_bzero(secret, secret_size);
    if (!accepted) {
        struct timespec delay = {.tv_sec = 1};
        while (nanosleep(&delay, &delay) && errno == EINTR) {
        }
    }
    if (eventfd_write(completion, 1) != 0)
        _exit(1);
    return NULL;
}

bool snow_auth_start(void) {
    if (running)
        return false;
    if (keyboard && length && !overflow && !pthread_create(&worker, NULL, verify, NULL)) {
        running = true;
        return true;
    }
    snow_auth_clear();
    return false;
}

// Service Wayland even during a slow account check. Join before reading
// the decision, and only consume it once.
int snow_auth_wait(int wayland) {
    struct pollfd fds[] = {{wayland, POLLIN, 0}, {completion, POLLIN, 0}};
    if (!running)
        return -1;
    while (poll(fds, 2, -1) < 0)
        if (errno != EINTR)
            return -1;
    if (fds[0].revents)
        return 0;
    eventfd_t number;
    if (fds[1].revents != POLLIN || eventfd_read(completion, &number) || number != 1 ||
        pthread_join(worker, NULL))
        return -1;
    running = false;
    snow_auth_clear();
    return accepted ? 1 : 2;
}
#endif
