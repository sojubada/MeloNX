//
//  MeloNX-tvOS-Bridging-Header.h
//
//  Same declarations as src/MeloNX/MeloNX/Core/MeloNX-Bridging-Header.h, minus
//  IOKit (not in the tvOS SDK; only used for iOS 26 TXM detection) and the RamDonor
//  AR-extension header (that extension point does not exist on tvOS).
//  NativeOptions.h is found through HEADER_SEARCH_PATHS = src/MeloNX/MeloNX/Core.
//

#ifndef MeloNX_tvOS_BridgingHeader_h
#define MeloNX_tvOS_BridgingHeader_h

#include <SDL3/SDL.h>
#include <SDL3/SDL_main.h>
#include <Foundation/Foundation.h>
#include <setjmp.h>
#include <stdbool.h>
#include <signal.h>
#include <stdint.h>
#include "Models/Options/NativeOptions.h"

struct GameInfoC {
    long FileSize;
    char TitleName[512];
    char TitleId[32];
    char Developer[256];
    char Version[16];
    unsigned char* ImageData;
    unsigned int ImageSize;
};

struct DlcNcaListItemC {
    char Path[256];
    unsigned long long TitleId;
};

struct DlcNcaListC {
    bool success;
    unsigned int size;
    struct DlcNcaListItemC* items;
};

struct SaveDataPathC {
    bool success;
    char* value;
};

struct AvatarArrayC {
    int Count;
    struct AvatarInfoC* Avatars;
};

struct AvatarInfoC {
    unsigned char* ImageData;
    int ImageSize;
    char* FileName;
};


// User profiles (Library.cs add_user / delete_user / select_user / get_users).
struct UserInfoC {
    char* UserId;
    char* Name;
    unsigned char IsOpened;
};

struct UserArrayC {
    int Count;
    struct UserInfoC* Users;
};

void add_user(const char* name);
void delete_user(const char* userId);
void select_user(const char* userId);
struct UserArrayC get_users(void);
void free_users(struct UserArrayC users);

// Library.cs: content meta of a game file as UTF-8 JSON (free with free_native_string),
// and the virtual amiibo reader of the running game.
char* get_content_meta(const char* path);
void free_native_string(char* value);
int amiibo_searching_device(void);
int scan_amiibo(const char* amiiboId, int randomUuid);


typedef void (*DataCallbackFn)(const void* data, void* userData);

typedef struct {
    void*   ptr;
    int32_t len;
} CallbackData;

void RegisterCallback(const char* name, DataCallbackFn callback, void* userData);
void UnregisterCallback(const char* name);

uint8_t InvokeCallback(const char* name, const void* data, int32_t len);

uint64_t execute_function_pointer(void* functionPtr);

void report_memory_pressure(uint8_t critical);

void offer_donated_memory(void* baseAddress, uint64_t size);

void withdraw_donated_memory(void);

uint8_t offer_donated_gpu_memory(void* baseAddress, uint64_t size);
uint8_t withdraw_donated_gpu_memory(void);
uint64_t execute_guest_function_pointer(void* functionPtr, void* nativeContextPtr);

#endif /* MeloNX_tvOS_BridgingHeader_h */
