CC      ?= cc
CFLAGS  := -std=c11 -O2 -Wall -Wextra -Werror -D_POSIX_C_SOURCE=200809L -D_DARWIN_C_SOURCE -I.
LDFLAGS := -lm
BUILD   := .build
TARGET  := $(BUILD)/tmux-tui
TESTBIN := $(BUILD)/tmux-tui-test

COMMON_SRCS := \
	common/strbuf.c \
	common/screen.c \
	common/term.c \
	common/theme.c \
	common/ui.c \
	common/tmux_api.c

APP_SRCS := \
	main.c \
	$(COMMON_SRCS) \
	picker/picker.c \
	persist/persist.c \
	notify/notify.c \
	purgatory/purgatory.c

TEST_SRCS := \
	tests/test_main.c \
	$(COMMON_SRCS) \
	picker/picker.c \
	persist/persist.c \
	notify/notify.c \
	purgatory/purgatory.c

.PHONY: all build test clean

all: build

build: $(TARGET)

$(BUILD):
	@mkdir -p $(BUILD)

$(TARGET): $(APP_SRCS) common/strbuf.h common/screen.h common/term.h common/theme.h common/ui.h common/tmux_api.h picker/picker.h persist/persist.h notify/notify.h purgatory/purgatory.h | $(BUILD)
	@$(CC) $(CFLAGS) $(APP_SRCS) $(LDFLAGS) -o $(TARGET).tmp.$$$$ && mv -f $(TARGET).tmp.$$$$ $(TARGET)

test: $(TEST_SRCS) | $(BUILD)
	@$(CC) $(CFLAGS) -DTMUX_TUI_TESTING $(TEST_SRCS) $(LDFLAGS) -o $(TESTBIN) && $(TESTBIN)

clean:
	@rm -rf $(BUILD)
