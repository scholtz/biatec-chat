// BCHAT-087: the text of a key store error is the one that was thrown, and it holds no internal status. Makes, opens and deletes no key.
#include "../runner/keystore.cpp"

#include <cstdio>

using namespace keystore;

static int failed = 0;
static void Check(bool ok, const char* what) {
  printf("  %s %s\n", ok ? "ok  " : "FAIL", what);
  if (!ok) failed++;
}

// What the worker of key_channels.cpp does with an error: the code and the text are copied in the handler.
struct Answer {
  std::string code;
  std::string message;
};
template <typename Work>
static Answer AnswerOf(Work work) {
  try {
    work();
  } catch (const KeyError& e) {
    return {e.code(), e.what()};
  }
  return {};
}

int main() {
#if !defined(_HAS_EXCEPTIONS) || _HAS_EXCEPTIONS != 0
  Check(false, "this test must be built like the app, with _HAS_EXCEPTIONS=0");
#endif
  const std::string text(64, 'a');
  std::string source = text;
  const KeyError error("some_code", source);
  source.assign(64, 'b');  // the memory of the text is used for something else
  Check(error.what() == text, "the error owns its text");
  Check(error.code() == "some_code", "the error keeps its code");

  // As in DeleteEverywhere: the first failure is kept, and thrown after the original is gone.
  const Answer kept = AnswerOf([&text] {
    std::optional<KeyError> failure;
    try {
      throw KeyError("kept", std::string(text));
    } catch (const KeyError& e) {
      failure = e;
    }
    throw *failure;
  });
  Check(kept.code == "kept" && kept.message == text, "a copy owns its text too");

  const Answer empty = AnswerOf([] { throw KeyError("empty", ""); });
  Check(empty.code == "empty" && empty.message.empty(), "an empty text stays empty");

  const Answer large = AnswerOf([] { Sign(Use::kPresence, std::vector<uint8_t>(kMaxSignedBytes + 1)); });
  Check(large.code == "sign_failed" && large.message == "Too much data to sign.", "an error of the key store arrives whole");

  // A provider that is not open: Windows refuses the call with a status.
  const Answer refused = AnswerOf([] {
    const Handle provider;
    Handle key;
    OpenKey(provider, Use::kPresence, key);
  });
  Check(refused.code == "key_failed" && refused.message == "The key cannot be opened.", "the status of Windows is not in the text");

  printf(failed ? "FAILED: %d\n" : "ALL OK\n", failed);
  return failed;
}
