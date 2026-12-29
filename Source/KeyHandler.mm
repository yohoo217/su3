// Copyright (c) 2022 and onwards The McBopomofo Authors.
//
// Permission is hereby granted, free of charge, to any person
// obtaining a copy of this software and associated documentation
// files (the "Software"), to deal in the Software without
// restriction, including without limitation the rights to use,
// copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the
// Software is furnished to do so, subject to the following
// conditions:
//
// The above copyright notice and this permission notice shall be
// included in all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
// EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES
// OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
// NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
// HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
// WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
// FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR
// OTHER DEALINGS IN THE SOFTWARE.

#import "KeyHandler.h"
#import "LanguageModelManager+Privates.h"
#import "Mandarin.h"
#import "McBopomofo-Swift.h"
#import "McBopomofoLM.h"
#import "UTF8Helper.h"
#import "UserOverrideModel.h"
#import "reading_grid.h"

#import <algorithm>
#import <cstring>
#import <optional>
#import <sstream>
#import <string>
#import <unordered_map>
#import <unordered_set>
#import <fstream>
#import <utility>
#import <vector>

@import CandidateKit;
@import NSStringUtils;
@import OpenCCBridge;
@import ChineseNumbers;
@import RomanNumbers;
@import BopomofoBraille;

InputMode InputModeBopomofo = @"com.su3.inputmethod.su3.Bopomofo";
InputMode InputModePlainBopomofo = @"com.su3.inputmethod.su3.PlainBopomofo";

static const std::vector<std::string>& su3Dictionary()
{
    static const auto dictionary = [] {
        std::vector<std::string> result;
        std::ifstream file("/usr/share/dict/words");
        std::string word;
        while (std::getline(file, word)) {
            if (word.size() >= 4 && word.size() <= 40 &&
                word.find_first_not_of("abcdefghijklmnopqrstuvwxyz") == std::string::npos) {
                result.push_back(word);
            }
        }
        std::sort(result.begin(), result.end());
        return result;
    }();
    return dictionary;
}

// Keep short matches explicit. A standard Zhuyin syllable can have
// up to three letter keys before its tone.
static bool su3EnglishWord(const std::string &keys)
{
    if (keys.size() < 3) return false;
    static const std::unordered_set<std::string> englishWords = {
        "api", "app", "apple", "backend", "bug", "build", "chat", "chrome", "cloud",
        "code", "coffee", "debug", "deploy", "design", "docker", "email", "feature", "frontend",
        "git", "github", "hello", "icloud", "ipad", "iphone", "issue", "linkedin", "linux", "login", "mac", "meeting",
        "model", "office", "online", "openai", "project", "production", "python", "release",
        "review", "server", "slack", "swift", "team", "test", "update", "website", "youtube", "zoom"
    };
    if (englishWords.count(keys)) return true;
    if (keys.size() < 4) return false;
    const auto &dictionary = su3Dictionary();
    return std::binary_search(dictionary.begin(), dictionary.end(), keys);
}

static std::string su3EnglishSpelling(const std::string &word)
{
    static const std::unordered_map<std::string, std::string> spellings = {
        {"i", "I"}, {"iphone", "iPhone"}, {"ipad", "iPad"},
        {"icloud", "iCloud"}, {"openai", "OpenAI"},
        {"github", "GitHub"}, {"youtube", "YouTube"},
        {"linkedin", "LinkedIn"},
    };
    auto found = spellings.find(word);
    return found == spellings.end() ? word : found->second;
}

@implementation KeyHandler {
    std::shared_ptr<Formosa::Gramambular2::LanguageModel> _emptySharedPtr;

    // the reading buffer that takes user input
    Formosa::Mandarin::BopomofoReadingBuffer *_bpmfReadingBuffer;

    // language model
    McBopomofo::McBopomofoLM *_languageModel;

    // user override model
    McBopomofo::UserOverrideModel *_userOverrideModel;

    Formosa::Gramambular2::ReadingGrid *_grid;
    Formosa::Gramambular2::ReadingGrid::WalkResult _latestWalk;

    NSString *_inputMode;
    std::string _su3RawKeys;
    bool _su3FlipAmbiguousLetter;
    char _su3PendingPunctuation;
    char _su3PendingTone;
    bool _su3Replaying;
    bool _su3LiteralOverride;
    bool _su3CanUndoConversion;
    std::vector<NSUInteger> _su3ManualCapitals;
}

@synthesize delegate = _delegate;
@synthesize su3DeferConversion = _su3DeferConversion;
@synthesize su3CodeContext = _su3CodeContext;
@synthesize su3LearningDefaults = _su3LearningDefaults;
@synthesize localPredictionProvider = _localPredictionProvider;

- (NSString *)inputMode
{
    return _inputMode;
}

- (void)setInputMode:(NSString *)value
{
    NSString *newInputMode;
    McBopomofo::McBopomofoLM *newLanguageModel;

    if ([value isKindOfClass:[NSString class]] && [value isEqual:InputModePlainBopomofo]) {
        newInputMode = InputModePlainBopomofo;
        newLanguageModel = [LanguageModelManager languageModelPlainBopomofo];
        newLanguageModel->setPhraseReplacementEnabled(false);
    } else {
        newInputMode = InputModeBopomofo;
        newLanguageModel = [LanguageModelManager languageModelMcBopomofo];
        newLanguageModel->setPhraseReplacementEnabled(Preferences.phraseReplacementEnabled);
    }
    newLanguageModel->setExternalConverterEnabled(Preferences.chineseConversionStyle == ChineseConversionStyleModel);

    // Only apply the changes if the value is changed
    if (![_inputMode isEqualToString:newInputMode]) {
        [self clear];
        _inputMode = newInputMode;
        _languageModel = newLanguageModel;

        if (_grid == nullptr) {
            NSLog(@"warning: _grid used after release");
        }

        if (_grid != nullptr) {
            delete _grid;
            // This returns a shared_ptr that in turn points to an unmanaged object.
            std::shared_ptr<Formosa::Gramambular2::LanguageModel> lm(_emptySharedPtr, _languageModel);
            _grid = new Formosa::Gramambular2::ReadingGrid(lm);
            _grid->setReadingSeparator("-");
        }

        if (!_bpmfReadingBuffer->isEmpty()) {
            _bpmfReadingBuffer->clear();
        }
    }
}

- (void)dealloc
{
    delete _bpmfReadingBuffer;
    delete _grid;
}

- (instancetype)init
{
    self = [super init];
    if (self) {
        _bpmfReadingBuffer = new Formosa::Mandarin::BopomofoReadingBuffer(Formosa::Mandarin::BopomofoKeyboardLayout::StandardLayout());

        // create the lattice builder
        _languageModel = [LanguageModelManager languageModelMcBopomofo];
        _languageModel->setPhraseReplacementEnabled(Preferences.phraseReplacementEnabled);
        _userOverrideModel = [LanguageModelManager userOverrideModel];

        // This returns a shared_ptr that in turn points to an unmanaged object.
        std::shared_ptr<Formosa::Gramambular2::LanguageModel> lm(_emptySharedPtr, _languageModel);
        _grid = new Formosa::Gramambular2::ReadingGrid(lm);
        _grid->setReadingSeparator("-");

        static dispatch_once_t preload;
        dispatch_once(&preload, ^{
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                (void)su3Dictionary();
            });
        });
        _inputMode = InputModeBopomofo;
    }
    return self;
}

- (void)syncWithPreferences
{
    KeyboardLayout layout = Preferences.keyboardLayout;
    switch (layout) {
    case KeyboardLayoutStandard:
        _bpmfReadingBuffer->setKeyboardLayout(Formosa::Mandarin::BopomofoKeyboardLayout::StandardLayout());
        break;
    case KeyboardLayoutEten:
        _bpmfReadingBuffer->setKeyboardLayout(Formosa::Mandarin::BopomofoKeyboardLayout::ETenLayout());
        break;
    case KeyboardLayoutHsu:
        _bpmfReadingBuffer->setKeyboardLayout(Formosa::Mandarin::BopomofoKeyboardLayout::HsuLayout());
        break;
    case KeyboardLayoutEten26:
        _bpmfReadingBuffer->setKeyboardLayout(Formosa::Mandarin::BopomofoKeyboardLayout::ETen26Layout());
        break;
    case KeyboardLayoutHanyuPinyin:
        _bpmfReadingBuffer->setKeyboardLayout(Formosa::Mandarin::BopomofoKeyboardLayout::HanyuPinyinLayout());
        break;
    case KeyboardLayoutIBM:
        _bpmfReadingBuffer->setKeyboardLayout(Formosa::Mandarin::BopomofoKeyboardLayout::IBMLayout());
        break;
    default:
        _bpmfReadingBuffer->setKeyboardLayout(Formosa::Mandarin::BopomofoKeyboardLayout::StandardLayout());
        Preferences.keyboardLayout = KeyboardLayoutStandard;
    }
    _languageModel->setExternalConverterEnabled(Preferences.chineseConversionStyle == ChineseConversionStyleModel);
}

// Remember only a confirmed candidate and its two preceding phonetic readings.
// The key includes the full candidate reading, so a phrase and a single
// character sharing its last syllable never compete for the same preference.
- (NSString *)su3LearningKey:(NSString *)reading start:(size_t)start
{
    NSMutableString *key = [NSMutableString stringWithString:reading];
    const auto& readings = _grid->readings();
    for (int n = 0; n < 2 && start > 0; ++n) {
        const auto& previous = readings[--start];
        if (previous.empty() || previous[0] == '_' || previous == " ") break;
        [key appendFormat:@"|%@", @(previous.c_str())];
    }
    return key;
}

- (void)su3Remember:(NSString *)value reading:(NSString *)reading start:(size_t)start
{
    if (!self.su3LearningDefaults || _inputMode != InputModeBopomofo ||
        !reading.length || [reading hasPrefix:@"_"] || [reading isEqual:@" "]) return;
    NSString *key = [self su3LearningKey:reading start:start];
    NSMutableDictionary *entries = [[self.su3LearningDefaults dictionaryForKey:@"su3ChoicesV1"] mutableCopy];
    if (!entries) entries = [NSMutableDictionary dictionary];
    NSDictionary *last = entries[key];
    NSInteger count = [last[@"value"] isEqual:value] ? 2 : 1;
    entries[key] = @{@"value":value, @"count":@(count), @"time":@([NSDate date].timeIntervalSince1970)};
    if (entries.count > 512) {
        NSString *oldest = [entries keysSortedByValueUsingComparator:^NSComparisonResult(id a, id b) {
            return [a[@"time"] compare:b[@"time"]];
        }].firstObject;
        [entries removeObjectForKey:oldest];
    }
    [self.su3LearningDefaults setObject:entries forKey:@"su3ChoicesV1"];
}

// Prefer the longest match that still exists in the current dictionary.
- (NSDictionary *)su3ChoiceEndingAt:(size_t)index
{
    if (_inputMode != InputModeBopomofo || !self.su3LearningDefaults || index >= _grid->length()) return nil;
    NSDictionary *entries = [self.su3LearningDefaults dictionaryForKey:@"su3ChoicesV1"];
    if (!entries.count) return nil;
    const auto& readings = _grid->readings();
    NSMutableString *reading = [NSMutableString string];
    NSDictionary *best = nil;
    for (size_t length = 1; length <= Formosa::Gramambular2::ReadingGrid::kMaximumSpanLength && length <= index + 1; ++length) {
        size_t start = index + 1 - length;
        const auto& part = readings[start];
        if (part.empty() || part[0] == '_' || part == " ") break;
        if (reading.length) [reading insertString:@"-" atIndex:0];
        [reading insertString:@(part.c_str()) atIndex:0];
        NSDictionary *entry = entries[[self su3LearningKey:reading start:start]];
        if (!entry) continue;
        for (const auto& candidate : _grid->candidatesAt(index)) {
            if (candidate.reading == reading.UTF8String && [entry[@"value"] isEqual:@(candidate.value.c_str())]) {
                best = @{@"reading":[reading copy], @"value":entry[@"value"], @"count":entry[@"count"]};
                break;
            }
        }
    }
    return best;
}

- (void)fixNodeWithReading:(NSString *)reading value:(NSString *)value originalCursorIndex:(size_t)originalCursorIndex useMoveCursorAfterSelectionSetting:(BOOL)flag
{
    // Since WalkResult makes references to the current nodes, we must make a
    // copy of the walk that *has a copy* of the current nodes to capture the
    // current state. ReadingGrid::overrideCandidate() changes the state, and
    // so having a simple copy of latestWalk_ (auto prevWalk = _latestWalk;)
    // is NOT enough.
    Formosa::Gramambular2::ReadingGrid::WalkResult prevWalk = _latestWalk.copyWithFixedNodes();

    size_t actualCursor = self.actualCandidateCursorIndex;
    Formosa::Gramambular2::ReadingGrid::Candidate candidate(reading.UTF8String, value.UTF8String);
    if (!_grid->overrideCandidate(actualCursor, candidate)) {
        return;
    }

    [self _walk];

    // Update the user override model if warranted.
    size_t accumulatedCursor = 0;
    auto nodeIter = _latestWalk.findNodeAt(actualCursor, &accumulatedCursor);
    if (nodeIter == _latestWalk.nodes.cend()) {
        return;
    }
    Formosa::Gramambular2::ReadingGrid::NodePtr currentNode = *nodeIter;
    if (flag && currentNode && accumulatedCursor >= currentNode->spanningLength()) {
        [self su3Remember:value reading:reading start:accumulatedCursor - currentNode->spanningLength()];
    }
    if (!self.su3LearningDefaults && currentNode != nullptr && currentNode->currentUnigram().score() > -8) {
        _userOverrideModel->observe(prevWalk, _latestWalk, self.actualCandidateCursorIndex, [NSDate date].timeIntervalSince1970);
    }

    if (currentNode != nullptr && flag && Preferences.moveCursorAfterSelectingCandidate) {
        _grid->setCursor(accumulatedCursor);
    } else {
        _grid->setCursor(originalCursorIndex);
    }
}

- (void)fixNodeForAssociatedPhraseWithPrefixAt:(size_t)prefixCursorIndex prefixReading:(NSString *)pfxReading prefixValue:(NSString *)pfxValue associatedPhraseReading:(NSString *)phraseReading associatedPhraseValue:(NSString *)phraseValue
{

    if (_grid->length() == 0) {
        return;
    }

    // Unlike actualCandidateCursorIndex() which takes the Hanyin/MS IME cursor
    // modes into consideration, prefixCursorIndex is *already* the actual node
    // position in the grid. The only boundary condition is when prefixCursorIndex
    // is at the end. That's when we should decrement by one.
    size_t actualPrefixCursorIndex = (prefixCursorIndex == _grid->length())
        ? prefixCursorIndex - 1
        : prefixCursorIndex;
    // First of all, let's find the target node where the prefix is found. The
    // node may not be exactly the same as the prefix.
    size_t accumulatedCursor = 0;
    auto nodeIter = _latestWalk.findNodeAt(actualPrefixCursorIndex, &accumulatedCursor);

    // Should not happen. The end location must be >= the node's spanning length.
    if (accumulatedCursor < (*nodeIter)->spanningLength()) {
        return;
    }

    // Let's do a split override. If a node is now ABCD, let's make four overrides
    // A-B-C-D, essentially splitting the node. Why? Because we're inserting an
    // associated phrase. Say the phrase is BCEF with the prefix BC. If we don't
    // do the override, the nodes that represent A and D may not carry the same
    // values after the next walk, since the underlying reading is now a-bcef-d
    // and that does not necessary guarantee that A and D will be there.
    std::vector<std::string> originalNodeValues = McBopomofo::Split((*nodeIter)->value());
    if (originalNodeValues.size() == (*nodeIter)->spanningLength()) {
        // Only performs this if the condition is satisfied.
        size_t overrideIndex = accumulatedCursor - (*nodeIter)->spanningLength();
        for (const auto& value : originalNodeValues) {
            _grid->overrideCandidate(overrideIndex, value);
            ++overrideIndex;
        }
    }

    std::string prefixReading(pfxReading.UTF8String);
    std::string prefixValue(pfxValue.UTF8String);

    // Now, we override the prefix candidate again. This provides us with
    // information for how many more we need to fill in to complete the
    // associated phrase.
    Formosa::Gramambular2::ReadingGrid::Candidate prefixCandidate { prefixReading,
        prefixValue };
    if (!_grid->overrideCandidate(actualPrefixCursorIndex, prefixCandidate)) {
        return;
    }
    [self _walk];

    // Now we've set ourselves up. Because associated phrases require the strict
    // one-reading-for-one-value rule, we can comfortably count how many readings
    // we'll need to insert. First, let's move to the end of the newly overridden
    // phrase.
    nodeIter = _latestWalk.findNodeAt(actualPrefixCursorIndex, &accumulatedCursor);
    _grid->setCursor(accumulatedCursor);

    std::string associatedPhraseReading(phraseReading.UTF8String);
    std::string associatedPhraseValue(phraseValue.UTF8String);
    std::vector<std::string> associatedPhraseValues = McBopomofo::Split(associatedPhraseValue);

    // Compute how many more reading do we have to insert.
    size_t nodeSpanningLength = (*nodeIter)->spanningLength();
    std::vector<std::string> splitReadings = McBopomofo::AssociatedPhrasesV2::SplitReadings(associatedPhraseReading);
    size_t splitReadingsSize = splitReadings.size();
    if (nodeSpanningLength >= splitReadingsSize) {
        // Shouldn't happen
        return;
    }

    for (size_t i = nodeSpanningLength; i < splitReadingsSize; i++) {
        _grid->insertReading(splitReadings[i]);
        ++accumulatedCursor;
        if (i < associatedPhraseValues.size()) {
            _grid->overrideCandidate(accumulatedCursor, associatedPhraseValues[i]);
        }
        _grid->setCursor(accumulatedCursor);
    }

    // Finally, let's override with the full associated phrase's value.
    if (!_grid->overrideCandidate(actualPrefixCursorIndex,
            associatedPhraseValue)) {
        // Shouldn't happen
    }

    [self _walk];
    // Cursor is already at accumulatedCursor, so no more work here.
}

- (void)clear
{
    _su3RawKeys.clear();
    _su3FlipAmbiguousLetter = false;
    _su3PendingPunctuation = 0;
    _su3PendingTone = 0;
    _su3LiteralOverride = false;
    _su3CanUndoConversion = false;
    _su3ManualCapitals.clear();
    _bpmfReadingBuffer->clear();
    _grid->clear();
    _latestWalk = Formosa::Gramambular2::ReadingGrid::WalkResult {};
}

// Only include whole nodes before the insertion point or target reading.
- (NSString *)su3TextBeforeReading:(size_t)index
{
    std::string text;
    for (const auto& node : _latestWalk.nodes) {
        if (node->spanningLength() > index) break;
        text += node->value();
        index -= node->spanningLength();
    }
    return @(text.c_str());
}

- (NSString *)su3Completion
{
    if (_su3RawKeys.size() < 3 || _su3RawKeys.size() >= 40) return nil;
    NSString *prefix = @(_su3RawKeys.c_str());
    NSString *cached = nil;
    if (self.localPredictionProvider) {
        cached = [self.localPredictionProvider cachedCompletionForPrefix:prefix
            precedingText:[self su3TextBeforeReading:_grid->cursor()]];
    }
    if (cached.length > prefix.length && cached.length <= 40 && [cached hasPrefix:prefix] &&
        [cached rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz"] invertedSet]].location == NSNotFound) return cached;
    for (const char *word : {"deploy", "coffee", "computer", "keyboard", "production", "frontend", "github", "banana"}) {
        if (_su3RawKeys == word) return nil;
        if (std::string(word).find(_su3RawKeys) == 0) return @(word);
    }
    const auto &words = su3Dictionary();
    auto match = std::lower_bound(words.begin(), words.end(), _su3RawKeys);
    if (match != words.end() && match->size() > _su3RawKeys.size() && match->find(_su3RawKeys) == 0) return @(match->c_str());
    return nil;
}

- (NSString *)su3ContinuationForText:(NSString *)text
{
    if (!self.localPredictionProvider || _inputMode != InputModeBopomofo ||
        !_su3RawKeys.empty() || !_bpmfReadingBuffer->isEmpty() ||
        _grid->cursor() != _grid->length() || text.length < 2) return nil;
    unichar last = [text characterAtIndex:text.length - 1];
    BOOL chinese = last >= 0x3400 && last <= 0x9fff;
    if (!chinese && !(last == ' ' && [[NSCharacterSet letterCharacterSet]
            characterIsMember:[text characterAtIndex:text.length - 2]])) return nil;
    return [self.localPredictionProvider cachedContinuationForText:text];
}

- (void)su3InsertWord:(const std::string&)word
{
    for (char ch : word) _grid->insertReading("_letter_" + std::string(1, (char)toupper(ch)));
    [self _walk];
}

- (BOOL)su3HasReading:(const std::string&)keys
{
    if (keys.empty() || keys.size() > 4) return NO;
    auto layout = _bpmfReadingBuffer->keyboardLayout();
    auto syllable = layout->syllableFromKeySequence(keys);
    return layout->keySequenceFromSyllable(syllable) == keys &&
        _languageModel->hasUnigrams(syllable.composedString());
}

- (BOOL)su3ToggleReading
{
    if (!_bpmfReadingBuffer->isEmpty()) return NO;
    if (!_su3RawKeys.empty()) {
        if (![self su3HasReading:_su3RawKeys]) return NO;
        auto syllable = _bpmfReadingBuffer->keyboardLayout()->syllableFromKeySequence(_su3RawKeys);
        _grid->insertReading(syllable.composedString());
        _su3RawKeys.clear();
        _su3LiteralOverride = false;
    } else {
        if (!_grid->cursor()) return NO;
        auto reading = _grid->readings()[_grid->cursor() - 1];
        if (reading.empty() || reading[0] == '_' || reading == " ") return NO;
        auto syllable = Formosa::Mandarin::BopomofoSyllable::FromComposedString(reading);
        _su3RawKeys = _bpmfReadingBuffer->keyboardLayout()->keySequenceFromSyllable(syllable);
        _grid->deleteReadingBeforeCursor();
        _su3LiteralOverride = true;
    }
    [self _walk];
    return YES;
}

- (BOOL)su3MatchesEnglish
{
    if (_su3RawKeys.empty()) return NO;
    if (_su3LiteralOverride) return YES;
    if (![self su3HasReading:_su3RawKeys]) return YES;
    if (_su3RawKeys.size() != 1) return NO;
    bool followsChinese = false;
    for (auto values = _latestWalk.valuesAsStrings(); !values.empty(); values.pop_back()) {
        const auto& value = values.back();
        if (value.empty() || value == " ") continue;
        unsigned char last = value.back();
        followsChinese = last >= 0x80;
        break;
    }
    return !followsChinese != _su3FlipAmbiguousLetter;
}

- (void)handleForceCommitWithStateCallback:(void (^)(InputState *))stateCallback
{
    if (_bpmfReadingBuffer->isEmpty() && _grid->length() == 0 && _su3RawKeys.empty()) {
        // No-op if both are empty.
        return;
    }

    if (_su3PendingTone) {
        char tone = _su3PendingTone;
        _su3PendingTone = 0;
        std::string keys = _su3RawKeys + tone;
        if ([self su3HasReading:keys]) {
            auto syllable = _bpmfReadingBuffer->keyboardLayout()->syllableFromKeySequence(keys);
            _grid->insertReading(syllable.composedString());
            _su3RawKeys.clear();
            [self _walk];
        }
    }
    // Preserve a recognized English preview on focus changes.
    if (![self su3MatchesEnglish]) _bpmfReadingBuffer->clear();
    InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
    [self clear];

    InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:inputting.composingBuffer];
    stateCallback(committing);
}

- (std::string)_currentLayout
{
    NSString *keyboardLayoutName = Preferences.keyboardLayoutName;
    std::string layout = std::string(keyboardLayoutName.UTF8String) + "_";
    return layout;
}

- (BOOL)handleInput:(KeyHandlerInput *)input state:(InputState *)inState stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    InputState *state = inState;
    UniChar charCode = input.charCode;
    McBopomofoEmacsKey emacsKey = input.emacsKey;
    if (_su3PendingTone && !_su3Replaying) {
        char tone = _su3PendingTone;
        _su3PendingTone = 0;
        if (charCode == 8) {
            stateCallback([self buildInputtingState]);
            return YES;
        }
        _su3Replaying = true;
        KeyHandlerInput *replay = [[KeyHandlerInput alloc] initWithInputText:[NSString stringWithFormat:@"%c", tone]
            keyCode:0 charCode:tone flags:0 isVerticalMode:input.useVerticalMode inputTextIgnoringModifiers:nil];
        [self handleInput:replay state:state stateCallback:^(InputState *next) {
            stateCallback(next);
        } errorCallback:errorCallback];
        _su3Replaying = false;
        state = [self buildInputtingState];
    }

    BOOL shortcut = input.isControlHold && !input.isCommandHold && !input.isOptionHold &&
        !input.isShiftHold && [input.inputTextIgnoringModifiers isEqual:Preferences.su3ToggleKey];
    BOOL undo = _su3CanUndoConversion && charCode == 8 && !input.isControlHold &&
        !input.isCommandHold && !input.isOptionHold;
    _su3CanUndoConversion = false;
    if (_inputMode == InputModeBopomofo && [state isKindOfClass:[InputStateInputting class]] &&
        (shortcut || undo) && [self su3ToggleReading]) {
        stateCallback([self buildInputtingState]);
        return YES;
    }
    if (_su3LiteralOverride && (charCode == 13 || charCode == 32)) {
        InputStateInputting *preview = (InputStateInputting *)[self buildInputtingState];
        NSString *text = charCode == 32 ? [preview.composingBuffer stringByAppendingString:@" "] : preview.composingBuffer;
        [self clear];
        stateCallback([[InputStateCommitting alloc] initWithPoppedText:text]);
        stateCallback([[InputStateEmptyIgnoringPreviousState alloc] init]);
        return YES;
    }
    if (_su3LiteralOverride && (input.isShiftHold || input.isCommandHold ||
        input.isOptionHold || input.isCursorBackward || input.isCursorForward ||
        input.isHome || input.isEnd)) {
        [self handleForceCommitWithStateCallback:stateCallback];
        stateCallback([[InputStateEmptyIgnoringPreviousState alloc] init]);
        return NO;
    }


    // MARK: Handle Selecting Feature
    if ([state isKindOfClass:[InputStateSelectingFeature class]] ||
        [state isKindOfClass:[InputStateSelectingDateMacro class]]) {
        return [self _handleCandidateState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Handle Big5 Input
    if ([state isKindOfClass:[InputStateBig5 class]]) {
        return [self _handleBig5State:state input:input stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Handle Chinese Number Input
    if ([state isKindOfClass:[InputStateNumber class]]) {
        BOOL result = [self _handleNumberState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
        if (!result) {
            InputStateNumber *numberState = (InputStateNumber *)state;
            if (!numberState.candidates.count) {
                return YES;
            }
            [self _handleCandidateState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
        }
        return YES;
    }

    if ([state isKindOfClass:[InputStateIcuTransform class]]) {
        BOOL result = [self _handleIcuTansformState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
        if (!result) {
            InputStateIcuTransform *icuTransformState = (InputStateIcuTransform *)state;
            if (!icuTransformState.candidates.count) {
                return YES;
            }
            [self _handleCandidateState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
        }
        return YES;
    }

    // Accept only the suggestion actually rendered for this composition.
    if ([state isKindOfClass:[InputStateInputting class]] && !input.isShiftHold &&
        !input.isControlHold && !input.isCommandHold && !input.isCapsLockOn) {
        InputStateInputting *current = (InputStateInputting *)state;
        if (current.continuation.length && !input.isOptionHold && charCode == 27) {
            current.dismissedContinuation = YES;
            current.continuation = @"";
            current.tooltip = @"";
            stateCallback(current);
            return YES;
        }
        BOOL partial = input.isOptionHold && input.isRight;
        if (current.continuation.length && (partial || (!input.isOptionHold && charCode == 9))) {
            NSString *suffix = partial ? current.firstContinuationWord : current.continuation;
            NSString *text = [current.composingBuffer stringByAppendingString:suffix];
            [self clear];
            stateCallback([[InputStateCommitting alloc] initWithPoppedText:text]);
            stateCallback([[InputStateEmptyIgnoringPreviousState alloc] init]);
            return YES;
        }
    }

    // if the inputText is empty, it's a function key combination, we ignore it
    if (!input.inputText.length) {
        return NO;
    }

    // if the composing buffer is empty and there's no reading, and there is some function key combination, we ignore it
    BOOL isFunctionKey = (input.isCommandHold || input.isOptionHold || input.isNumericPad) || input.isControlHotKey;
    if (![state isKindOfClass:[InputStateNotEmpty class]] && ![state isKindOfClass:[InputStateAssociatedPhrasesPlain class]] && !([state isKindOfClass:[InputStateAssociatedPhrases class]] && [(InputStateAssociatedPhrases *)state autoTriggered]) && isFunctionKey) {
        return NO;
    }

    // Caps Lock processing : if Caps Lock is on, temporarily disable bopomofo.
    if (charCode == 8 || charCode == 13 || input.isAbsorbedArrowKey || input.isExtraChooseCandidateKey || input.isCursorForward || input.isCursorBackward) {
        // do nothing if backspace is pressed -- we ignore the key
    } else if (input.isCapsLockOn) {
        // process all possible combination, we hope.
        [self clear];
        InputStateEmpty *emptyState = [[InputStateEmpty alloc] init];
        stateCallback(emptyState);

        // first commit everything in the buffer.
        if (input.isShiftHold) {
            return NO;
        }

        // if ASCII but not printable, don't use insertText:replacementRange: as many apps don't handle non-ASCII char insertions.
        if (charCode < 0x80 && !isprint(charCode)) {
            return NO;
        }

        // when shift is pressed, don't do further processing, since it outputs capital letter anyway.
        InputStateCommitting *committingState = [[InputStateCommitting alloc] initWithPoppedText:input.inputText.lowercaseString];
        stateCallback(committingState);
        stateCallback(emptyState);
        return YES;
    }

    if (input.isNumericPad && !Preferences.selectCandidateWithNumericKeypad) {
        if (!input.isLeft && !input.isRight && !input.isDown && !input.isUp && charCode != 32 && isprint(charCode)) {
            [self clear];
            InputStateEmpty *emptyState = [[InputStateEmpty alloc] init];
            stateCallback(emptyState);
            InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:input.inputText.lowercaseString];
            stateCallback(committing);
            stateCallback(emptyState);
            return YES;
        }
    }

    // MARK: Handle Associated Phrases
    if ([state isKindOfClass:[InputStateAssociatedPhrasesPlain class]]) {
        BOOL result = [self _handleCandidateState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
        if (result) {
            return YES;
        }
        state = [[InputStateEmpty alloc] init];
        stateCallback(state);
    }

    if ([state isKindOfClass:[InputStateAssociatedPhrases class]]) {
        BOOL result = [self _handleCandidateState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
        if (result) {
            return YES;
        }
        if ([(InputStateAssociatedPhrases *)state autoTriggered]) {
            state = [self buildInputtingState];
            stateCallback(state);
        } else {
            return YES;
        }
    }

    // MARK: Handle Candidates
    if ([state isKindOfClass:[InputStateChoosingCandidate class]]) {
        return [self _handleCandidateState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Handle Other States with Menu
    if ([state isKindOfClass:[InputStateSelectingDictionary class]] ||
        [state isKindOfClass:[InputStateShowingCharInfo class]] ||
        [state isKindOfClass:[InputStateCustomMenu class]]) {
        return [self _handleCandidateState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Handle Marking
    if ([state isKindOfClass:[InputStateMarking class]]) {
        InputStateMarking *marking = (InputStateMarking *)state;
        if ([self _handleMarkingState:(InputStateMarking *)state input:input stateCallback:stateCallback errorCallback:errorCallback]) {
            return YES;
        }
        state = [marking convertToInputting];
        stateCallback(state);
    }

    BOOL unmodified = !input.isShiftHold && !input.isControlHold &&
        !input.isCommandHold && !input.isOptionHold && !input.isCapsLockOn;
    BOOL composing = [state isKindOfClass:[InputStateInputting class]] ||
        [state isKindOfClass:[InputStateEmpty class]] ||
        [state isKindOfClass:[InputStateEmptyIgnoringPreviousState class]];
    if (_inputMode == InputModeBopomofo && composing && input.isShiftHold &&
        !input.isControlHold && !input.isCommandHold && !input.isOptionHold &&
        !input.isCapsLockOn && charCode >= 'A' && charCode <= 'Z' &&
        !Preferences.switchInputSourceUponShiftLetterKeyComboEnabled &&
        (!_su3RawKeys.empty() || _grid->length() == 0 || !_su3ManualCapitals.empty()) &&
        _bpmfReadingBuffer->keyboardLayout() == Formosa::Mandarin::BopomofoKeyboardLayout::StandardLayout()) {
        if (!_su3RawKeys.empty()) {
            for (char key : _su3RawKeys)
                _grid->insertReading("_letter_" + std::string(1, (char)toupper(key)));
            _su3RawKeys.clear();
            _bpmfReadingBuffer->clear();
            [self _walk];
        }
        NSUInteger position = ((InputStateInputting *)[self buildInputtingState]).cursorIndex;
        _grid->insertReading("_letter_" + std::string(1, (char)charCode));
        _su3ManualCapitals.push_back(position);
        [self _walk];
        stateCallback([self buildInputtingState]);
        return YES;
    }
    if ((charCode == 8 && _su3RawKeys.empty()) || input.isCursorBackward || input.isCursorForward)
        _su3ManualCapitals.clear();
    const bool track = _inputMode == InputModeBopomofo && composing && unmodified &&
        _bpmfReadingBuffer->keyboardLayout() == Formosa::Mandarin::BopomofoKeyboardLayout::StandardLayout();
    // Recover one adjacent transposition only when the tone identifies a
    // unique dictionary-backed reading. Keep exact readings unchanged.
    if (track && self.su3DeferConversion && !self.su3CodeContext &&
        !_su3Replaying && _su3RawKeys.size() >= 2 && _su3RawKeys.size() <= 3 &&
        charCode > 0 && charCode < 128 && std::strchr("3467", (char)charCode) &&
        ![self su3HasReading:_su3RawKeys + (char)charCode]) {
        std::string corrected;
        bool ambiguous = false;
        for (size_t i = 1; i < _su3RawKeys.size(); ++i) {
            std::string trial = _su3RawKeys;
            std::swap(trial[i-1], trial[i]);
            if (trial == _su3RawKeys || ![self su3HasReading:trial + (char)charCode]) continue;
            if (!corrected.empty() && corrected != trial) ambiguous = true;
            corrected = trial;
        }
        if (!corrected.empty() && !ambiguous) {
            _su3RawKeys = corrected;
            _su3PendingTone = (char)charCode;
            stateCallback([self buildInputtingState]);
            return YES;
        }
    }
    if (track && self.su3DeferConversion && !self.su3CodeContext && !_su3Replaying && !_su3RawKeys.empty() &&
        charCode != 0 && charCode < 128 && std::strchr("3467", (char)charCode)) {
        std::string reading = _su3RawKeys + (char)charCode;
        if ([self su3HasReading:reading]) {
            _su3PendingTone = (char)charCode;
            stateCallback([self buildInputtingState]);
            return YES;
        }
    }
    if (self.su3CodeContext && track && !_su3RawKeys.empty()) {
        if (charCode >= '0' && charCode <= '9') {
            InputStateInputting *preview = (InputStateInputting *)[self buildInputtingState];
            NSString *text = [preview.composingBuffer stringByAppendingFormat:@"%c", (char)charCode];
            [self clear];
            stateCallback([[InputStateCommitting alloc] initWithPoppedText:text]);
            stateCallback([[InputStateEmptyIgnoringPreviousState alloc] init]);
            return YES;
        }
    }
    // A comma, period or semicolon is also a Zhuyin key on the standard
    // layout. Show ASCII punctuation after Chinese and reinterpret it only
    // when an explicit tone completes a valid syllable.
    if (_su3PendingPunctuation) {
        char pending = _su3PendingPunctuation;
        _su3PendingPunctuation = 0;
        if (track && _su3RawKeys.empty() && _bpmfReadingBuffer->isEmpty() &&
            _grid->cursor() > 0 && charCode < 128 && charCode != 0 &&
            std::strchr("3467", (char)charCode)) {
            std::string reading(1, pending);
            reading.push_back((char)charCode);
            if ([self su3HasReading:reading]) {
                _grid->deleteReadingBeforeCursor();
                [self _walk];
                _su3RawKeys.assign(1, pending);
            }
        }
    }
    if (track && _su3RawKeys.empty() &&
        _bpmfReadingBuffer->isEmpty() && _grid->cursor() > 0 &&
        (charCode == ',' || charCode == '.' || charCode == ';')) {
        NSString *before = [self su3TextBeforeReading:_grid->cursor()];
        unichar last = before.length ? [before characterAtIndex:before.length - 1] : 0;
        if (last >= 0x3400 && last <= 0x9fff) {
            std::string prefix = Preferences.halfWidthPunctuationEnabled ? "_half_punctuation_" : "_punctuation_";
            std::string reading = charCode == ',' ? prefix + "Standard_<" :
                (charCode == '.' ? prefix + "Standard_>" : prefix + ";");
            if (_languageModel->hasUnigrams(reading)) {
                _grid->insertReading(reading);
                [self _walk];
                _su3PendingPunctuation = (char)charCode;
                stateCallback([self buildInputtingState]);
                return YES;
            }
        }
    }
    // A shifted Latin letter followed by a digit is commonly an identifier.
    // Preserve it before the tone handler can reinterpret the digit.
    if (track && !_su3ManualCapitals.empty() && _su3RawKeys.empty() &&
        _bpmfReadingBuffer->isEmpty() && charCode >= '0' && charCode <= '9') {
        InputStateInputting *preview = (InputStateInputting *)[self buildInputtingState];
        NSString *text = [preview.composingBuffer stringByAppendingFormat:@"%c", (char)charCode];
        [self clear];
        stateCallback([[InputStateCommitting alloc] initWithPoppedText:text]);
        stateCallback([[InputStateEmptyIgnoringPreviousState alloc] init]);
        return YES;
    }
    // A preview is lossless. Feeding arbitrary letters to the phonetic buffer
    // here would overwrite earlier consonants before the boundary is known.
    if (track && charCode >= 'a' && charCode <= 'z' && _bpmfReadingBuffer->isEmpty()) {
        _su3FlipAmbiguousLetter = false;
        _su3RawKeys.push_back(static_cast<char>(charCode));
        stateCallback([self buildInputtingState]);
        return YES;
    }
    if (track && charCode == 9) {
        if (_su3RawKeys.size() == 1 && _bpmfReadingBuffer->keyboardLayout()
                ->keySequenceFromSyllable(_bpmfReadingBuffer->keyboardLayout()
                    ->syllableFromKeySequence(_su3RawKeys)) == _su3RawKeys) {
            _su3FlipAmbiguousLetter = !_su3FlipAmbiguousLetter;
            stateCallback([self buildInputtingState]);
            return YES;
        }
        NSString *completion = [self su3Completion];
        if (completion) {
            [self su3InsertWord:std::string(completion.UTF8String)];
            _su3RawKeys.clear();
            _bpmfReadingBuffer->clear();
            stateCallback([self buildInputtingState]);
            return YES;
        }
        if (!_su3RawKeys.empty()) return YES;
    }
    // A following nonletter phonetic key supplies evidence for the boundary.
    // Replay only an exact, dictionary-backed Zhuyin suffix after the English word.
    const bool finishFirstTone = charCode == ' ' || charCode == 13;
    if (track && charCode < 128 && !(charCode >= 'a' && charCode <= 'z') && !su3EnglishWord(_su3RawKeys) &&
        (finishFirstTone || (_bpmfReadingBuffer->isValidKey((char)charCode) && charCode != ' '))) {
        for (size_t n = _su3RawKeys.size(); n >= 3 && _su3RawKeys.size() - n <= 3; --n) {
            std::string suffix = _su3RawKeys.substr(n);
            if (!finishFirstTone) suffix.push_back((char)charCode);
            if (![self su3HasReading:suffix] ||
                !su3EnglishWord(_su3RawKeys.substr(0,n))) continue;
            [self su3InsertWord:_su3RawKeys.substr(0,n)];
            _bpmfReadingBuffer->clear();
            for (char key : _su3RawKeys.substr(n)) _bpmfReadingBuffer->combineKey(key);
            _su3RawKeys.clear();
            break;
        }
    }
    if (track && charCode == 8 && !_su3RawKeys.empty()) {
        _su3RawKeys.pop_back();
        _su3FlipAmbiguousLetter = false;
        if (_su3RawKeys.empty() && !_grid->length()) {
            [self clear];
            stateCallback([[InputStateEmptyIgnoringPreviousState alloc] init]);
            return YES;
        }
        stateCallback([self buildInputtingState]);
        return YES;
    } else {
        const bool moveCursor = input.isCursorBackward || input.isCursorForward;
        if (track && !_su3RawKeys.empty() && charCode > 32 && charCode < 127) {
            std::string keys = _su3RawKeys + static_cast<char>(charCode);
            bool phonetic = [self su3HasReading:keys];
            // A final such as ㄠ may require a tone to have a candidate.
            if (!phonetic && keys.size() < 4 && _bpmfReadingBuffer->isValidKey((char)charCode)) {
                for (char tone : std::string("3467")) {
                    if ([self su3HasReading:keys + tone]) { phonetic = true; break; }
                }
            }
            if (!phonetic) {
                InputStateInputting *preview = (InputStateInputting *)[self buildInputtingState];
                NSMutableString *text = [preview.composingBuffer mutableCopy];
                [text insertString:[NSString stringWithFormat:@"%c", (char)charCode] atIndex:preview.cursorIndex];
                [self clear];
                stateCallback([[InputStateCommitting alloc] initWithPoppedText:text]);
                stateCallback([[InputStateEmptyIgnoringPreviousState alloc] init]);
                return YES;
            }
        }
        if (track && (moveCursor || input.isHome || input.isEnd) &&
            !_su3RawKeys.empty() && ![self su3MatchesEnglish]) {
            errorCallback();
            stateCallback(state);
            return YES;
        }
        if (track && (moveCursor || finishFirstTone) && [self su3MatchesEnglish]) {
            _bpmfReadingBuffer->clear();
            for (char ch : _su3RawKeys) {
                _grid->insertReading("_letter_" + std::string(1, (char)toupper(ch)));
            }
            _su3RawKeys.clear();
            if (charCode == ' ') _grid->insertReading(" ");
            [self _walk];
            if (charCode == 13) {
                [self handleForceCommitWithStateCallback:stateCallback];
                stateCallback([[InputStateEmptyIgnoringPreviousState alloc] init]);
                return YES;
            }
            if (!moveCursor) {
                stateCallback([self buildInputtingState]);
                return YES;
            }
            // Continue through the normal cursor handler with editable letters.
            state = [self buildInputtingState];
        }
        if (!_su3RawKeys.empty()) {
            if (track && (finishFirstTone || (charCode > 32 && charCode < 127))) {
                for (char key : _su3RawKeys) _bpmfReadingBuffer->combineKey(key);
            } else if (charCode == 27) {
                return [self _handleEscWithState:state stateCallback:stateCallback errorCallback:errorCallback];
            } else {
                [self su3InsertWord:_su3RawKeys];
            }
        }
        _su3RawKeys.clear();
    }

    BOOL keyConsumedByReading = NO;
    BOOL skipBpmfHandling = input.isReservedKey || input.isControlHold;

    // MARK: Handle BPMF Keys

    // see if it's valid BPMF reading
    bool isValidKey = _bpmfReadingBuffer->isValidKey((char)charCode);
    if (!skipBpmfHandling && isValidKey) {
        _bpmfReadingBuffer->combineKey((char)charCode);
        keyConsumedByReading = YES;

        // if we have a tone marker, we have to insert the reading to the
        // builder in other words, if we don't have a tone marker, we just
        // update the composing buffer
        if (!_bpmfReadingBuffer->hasToneMarker()) {
            stateCallback([self buildInputtingState]);
            return YES;
        }
    }

    // Issue 753
    //
    // This allows users to use tone key to change an existing reading before
    // the current cursor.
    if (_bpmfReadingBuffer->hasToneMarkerOnly() && _grid->readings().size() > 0 && _grid->cursor() > 0 && Preferences.allowChangingPriorTone) {
        size_t cursor = _grid->cursor() - 1;
        const std::string& reading = _grid->readings()[cursor];
        if (!reading.empty() && reading[0] != '_') {
            Formosa::Mandarin::BopomofoReadingBuffer tmpBuffer(_bpmfReadingBuffer->keyboardLayout());
            Formosa::Mandarin::BopomofoSyllable syllable = Formosa::Mandarin::BopomofoSyllable::FromComposedString(reading);
            std::string keys = _bpmfReadingBuffer->keyboardLayout()->keySequenceFromSyllable(syllable);
            for (char k : keys) {
                tmpBuffer.combineKey(k);
            }
            tmpBuffer.combineKey((char)charCode);
            std::string newReading = tmpBuffer.syllable().composedString();
            if (_languageModel->hasUnigrams(newReading)) {
                _bpmfReadingBuffer->clear();
                _grid->deleteReadingBeforeCursor();
                _grid->insertReading(newReading);
                [self _walk];
                InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
                stateCallback(inputting);
                return YES;
            }
        }
    }

    BOOL composeReading = isValidKey && _bpmfReadingBuffer->hasToneMarker() && !_bpmfReadingBuffer->hasToneMarkerOnly();

    // see if we have composition if Enter/Space is hit and buffer is not empty
    // this is bit-OR'ed so that the tone marker key is also taken into account
    composeReading |= (!_bpmfReadingBuffer->isEmpty() && (charCode == 32 || charCode == 13));
    if (composeReading) {
        // combine the reading
        std::string reading = _bpmfReadingBuffer->syllable().composedString();

        // see if we have a unigram for this
        if (!_languageModel->hasUnigrams(reading)) {
            errorCallback();

            if (Preferences.keepReadingUponCompositionError) {
                stateCallback([self buildInputtingState]);
                return YES;
            }

            _bpmfReadingBuffer->clear();
            if (!_grid->length()) {
                stateCallback([[InputStateEmptyIgnoringPreviousState alloc] init]);
            } else {
                stateCallback([self buildInputtingState]);
            }
            return YES;
        }

        _grid->insertReading(reading);
        [self _walk];

        // get user override model suggestion
        if (self.su3LearningDefaults && _grid->cursor() > 0) {
            size_t index = _grid->cursor() - 1;
            NSDictionary *choice = [self su3ChoiceEndingAt:index];
            if ([choice[@"count"] integerValue] >= 2) {
                Formosa::Gramambular2::ReadingGrid::Candidate selected(
                    [choice[@"reading"] UTF8String], [choice[@"value"] UTF8String]);
                using Override = Formosa::Gramambular2::ReadingGrid::Node::OverrideType;
                auto strength = [choice[@"reading"] containsString:@"-"] ?
                    Override::kOverrideValueWithHighScore : Override::kOverrideValueWithScoreFromTopUnigram;
                if (_grid->overrideCandidate(index, selected, strength)) [self _walk];
            }
        } else if (_inputMode != InputModePlainBopomofo) {
            McBopomofo::UserOverrideModel::Suggestion suggestion = _userOverrideModel->suggest(_latestWalk, self.actualCandidateCursorIndex, [NSDate date].timeIntervalSince1970);
            if (!suggestion.empty()) {
                Formosa::Gramambular2::ReadingGrid::Node::OverrideType type = suggestion.forceHighScoreOverride ? Formosa::Gramambular2::ReadingGrid::Node::OverrideType::kOverrideValueWithHighScore : Formosa::Gramambular2::ReadingGrid::Node::OverrideType::kOverrideValueWithScoreFromTopUnigram;
                _grid->overrideCandidate(self.actualCandidateCursorIndex, suggestion.candidate, type);
                [self _walk];
            }
        }

        // then update the text
        _bpmfReadingBuffer->clear();
        _su3CanUndoConversion = track;

        InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
        stateCallback(inputting);

        if (_inputMode == InputModeBopomofo && Preferences.associatedPhrasesEnabled) {
            [self handleAssociatedPhraseWithState:(InputStateInputting *)inputting useVerticalMode:input.useVerticalMode stateCallback:stateCallback errorCallback:errorCallback autoTriggered:YES maxCandidateCount:2];
        } else if (_inputMode == InputModePlainBopomofo) {
            InputStateChoosingCandidate *choosingCandidates = [self _buildCandidateStateFromInputtingState:inputting useVerticalMode:input.useVerticalMode];

            if (choosingCandidates.candidates.count == 1) {
                [self clear];
                NSString *text = choosingCandidates.candidates.firstObject.value;
                NSString *candidateReading = choosingCandidates.candidates.firstObject.reading;
                InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:text];
                stateCallback(committing);

                if (!Preferences.associatedPhrasesEnabled) {
                    InputStateEmpty *empty = [[InputStateEmpty alloc] init];
                    stateCallback(empty);
                } else {
                    InputStateAssociatedPhrasesPlain *associatedPhrases = (InputStateAssociatedPhrasesPlain *)[self buildAssociatedPhrasePlainStateWithReading:candidateReading value:text useVerticalMode:input.useVerticalMode];
                    if (associatedPhrases) {
                        stateCallback(associatedPhrases);
                    } else {
                        InputStateEmpty *empty = [[InputStateEmpty alloc] init];
                        stateCallback(empty);
                    }
                }
            } else {
                stateCallback(choosingCandidates);
            }
        }

        // and tells the client that the key is consumed
        return YES;
    }

    // Indicates that the Bopomofo reading is not-empty but also not composed.
    // The only possibility for this to be true is that when the reading only
    // contains tone markers.
    if (keyConsumedByReading) {
        stateCallback([self buildInputtingState]);
        return true;
    }

    // MARK: Space and Down
    // keyCode 125 = Down, charCode 32 = Space
    if (_bpmfReadingBuffer->isEmpty() &&
        [state isKindOfClass:[InputStateNotEmpty class]] && (input.isExtraChooseCandidateKey || charCode == 32 || (input.useVerticalMode && (input.isVerticalModeOnlyChooseCandidateKey)))) {
        if (charCode == 32) {
            // if the spacebar is NOT set to be a selection key
            if (input.isShiftHold || !Preferences.chooseCandidateUsingSpace) {
                if (_grid->cursor() >= _grid->length()) {
                    NSString *composingBuffer = ((InputStateNotEmpty *)state).composingBuffer;
                    if (composingBuffer.length) {
                        InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:composingBuffer];
                        stateCallback(committing);
                    }
                    [self clear];
                    InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:@" "];
                    stateCallback(committing);
                    InputStateEmpty *empty = [[InputStateEmpty alloc] init];
                    stateCallback(empty);
                } else if (_languageModel->hasUnigrams(" ")) {
                    _grid->insertReading(" ");
                    [self _walk];
                    InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
                    stateCallback(inputting);
                }
                return YES;
            }
        }

        size_t originalCursorIndex = _grid->cursor();

        // Note: When the cursor is at the end of the composing buffer and the
        // preference that make McBopomofo be like MS Bopomofo are on, the
        // cursor should be moved to the begin of the last character.
        if (originalCursorIndex == _grid->length() && Preferences.selectPhraseAfterCursorAsCandidate && Preferences.moveCursorAfterSelectingCandidate) {
            _grid->setCursor(originalCursorIndex - 1);
        }
        InputStateChoosingCandidate *choosingCandidates = [self _buildCandidateStateFromInputtingState:(InputStateInputting *)[self buildInputtingState] useVerticalMode:input.useVerticalMode];
        choosingCandidates.originalCursorIndex = originalCursorIndex;
        stateCallback(choosingCandidates);
        return YES;
    }

    // MARK: Esc
    if (charCode == 27) {
        return [self _handleEscWithState:state stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Tab
    if (input.isTab) {
        return [self _handleTabState:state shiftIsHold:input.isShiftHold stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Cursor backward
    if (input.isCursorBackward || emacsKey == McBopomofoEmacsKeyBackward) {
        return [self _handleBackwardWithState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK:  Cursor forward
    if (input.isCursorForward || emacsKey == McBopomofoEmacsKeyForward) {
        return [self _handleForwardWithState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Home
    if (input.isHome || emacsKey == McBopomofoEmacsKeyHome) {
        return [self _handleHomeWithState:state stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: End
    if (input.isEnd || emacsKey == McBopomofoEmacsKeyEnd) {
        return [self _handleEndWithState:state stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: AbsorbedArrowKey
    if (input.isAbsorbedArrowKey || input.isExtraChooseCandidateKey) {
        return [self _handleAbsorbedArrowKeyWithState:state stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Backspace
    if (charCode == 8) {
        return [self _handleBackspaceWithState:state stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Delete
    if (input.isDelete || emacsKey == McBopomofoEmacsKeyDelete) {
        return [self _handleDeleteWithState:state stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Enter
    if (charCode == 13) {
        if (_inputMode == InputModeBopomofo && input.isControlHold) {
            NSString *string = @"";
            if (Preferences.controlEnterOutput == ControlEnterOutputOff) {
                errorCallback();
                return YES;
            }
            switch (Preferences.controlEnterOutput) {
            case ControlEnterOutputBpmfReading:
                string = [self _currentBpmfReading];
                break;
            case ControlEnterOutputHtmlRuby:
                string = [self _currentHtmlRuby];
                break;
            case ControlEnterOutputBrailleUnicode:
                string = [self _currentBraille:BrailleTypeUnicode];
                break;
            case ControlEnterOutputBrailleAscii:
                string = [self _currentBraille:BrailleTypeAscii];
                break;
            case ControlEnterOutputHanyuPinyin:
                string = [self _currentHanyuPinyin];
                break;
            default:
                break;
            }
            [self clear];

            InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:string];
            stateCallback(committing);
            InputStateEmpty *empty = [[InputStateEmpty alloc] init];
            stateCallback(empty);
            return YES;
        }
        if (Preferences.shiftEnterEnabled && _inputMode == InputModeBopomofo && input.isShiftHold &&
            [state isKindOfClass:[InputStateInputting class]]) {
            return [self handleAssociatedPhraseWithState:(InputStateInputting *)state useVerticalMode:input.useVerticalMode stateCallback:stateCallback errorCallback:errorCallback autoTriggered:NO maxCandidateCount:0];
        }
        return [self _handleEnterWithState:state stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Enter Big5 code mode
    if (input.isControlHold && (charCode == '`')) {
        if (Preferences.big5InputEnabled) {
            [self clear];
            if ([state isKindOfClass:[InputStateInputting class]]) {
                InputStateInputting *current = (InputStateInputting *)state;
                NSString *composingBuffer = current.composingBuffer;
                InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:composingBuffer];
                stateCallback(committing);
            }
            InputStateBig5 *big5 = [[InputStateBig5 alloc] initWithCode:@""];
            stateCallback(big5);
            return YES;
        }
    }

    if (input.isControlHold && (input.keyCode == 42)) {
        [self clear];
        if ([state isKindOfClass:[InputStateInputting class]]) {
            InputStateInputting *current = (InputStateInputting *)state;
            NSString *composingBuffer = current.composingBuffer;
            InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:composingBuffer];
            stateCallback(committing);
        }
        InputStateSelectingFeature *selecting = [[InputStateSelectingFeature alloc] init];
        stateCallback(selecting);
        return YES;
    }

    // MARK: Punctuation list
    if ((char)charCode == '`' && !(input.isControlHold || input.isCommandHold || input.isOptionHold)) {
        if (_languageModel->hasUnigrams("_punctuation_list")) {
            if (_bpmfReadingBuffer->isEmpty()) {
                _grid->insertReading("_punctuation_list");
                [self _walk];
                size_t originalCursorIndex = _grid->cursor();
                if (Preferences.selectPhraseAfterCursorAsCandidate) {
                    _grid->setCursor(originalCursorIndex - 1);
                }
                InputStateChoosingCandidate *choosingCandidate = [self _buildCandidateStateFromInputtingState:(InputStateInputting *)[self buildInputtingState] useVerticalMode:input.useVerticalMode];
                InputChoosingPunctuationList *choosingPunctuationList = [[InputChoosingPunctuationList alloc] initWithChoosingCandidate:choosingCandidate];
                choosingPunctuationList.originalCursorIndex = originalCursorIndex;
                stateCallback(choosingPunctuationList);
            } else { // If there is still unfinished bpmf reading, ignore the punctuation
                errorCallback();
            }
            return YES;
        }
    }

    // MARK: Punctuation
    // if nothing is matched, see if it's a punctuation key for current layout.

    std::string punctuationNamePrefix;
    if (input.isControlHold) {
        punctuationNamePrefix = "_ctrl_punctuation_";
    } else if (Preferences.halfWidthPunctuationEnabled) {
        punctuationNamePrefix = "_half_punctuation_";
    } else {
        punctuationNamePrefix = "_punctuation_";
    }
    std::string layout = [self _currentLayout];
    std::string customPunctuation = punctuationNamePrefix + layout + std::string(1, (char)charCode);
    if ([self _handlePunctuation:customPunctuation state:state usingVerticalMode:input.useVerticalMode stateCallback:stateCallback errorCallback:errorCallback]) {
        return YES;
    }

    // if nothing is matched, see if it's a punctuation key.
    std::string punctuation = punctuationNamePrefix + std::string(1, (char)charCode);
    if ([self _handlePunctuation:punctuation state:state usingVerticalMode:input.useVerticalMode stateCallback:stateCallback errorCallback:errorCallback]) {
        return YES;
    }

    if ((char)charCode >= 'A' && (char)charCode <= 'Z') {
        if (Preferences.switchInputSourceUponShiftLetterKeyComboEnabled) {
            [self clear];
            stateCallback([[InputStateSwitchingInputSource alloc] initWithSourceID:Preferences.switchInputSourceUponShiftLetterKeyComboInputSourceID]);
            return NO;
        }
        if (Preferences.letterBehavior == 1) {
            std::string letter = std::string("_letter_") + std::string(1, (char)charCode);
            if ([self _handlePunctuation:letter state:state usingVerticalMode:input.useVerticalMode stateCallback:stateCallback errorCallback:errorCallback]) {
                return YES;
            }
        } else {
            if ([state isKindOfClass:[InputStateNotEmpty class]]) {
                [self clear];
                InputStateEmpty *empty = [[InputStateEmpty alloc] init];
                stateCallback(empty);
                state = empty;
            }
        }
    }

    // still nothing, then we update the composing buffer (some app has
    // strange behavior if we don't do this, "thinking" the key is not
    // actually consumed)
    if ([state isKindOfClass:[InputStateNotEmpty class]] || !_bpmfReadingBuffer->isEmpty()) {
        errorCallback();
        stateCallback(state);
        return YES;
    }

    return NO;
}

- (BOOL)_handleTabState:(InputState *)state shiftIsHold:(BOOL)shiftIsHold stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (!_grid->length()) {
        return NO;
    }

    if (![state isKindOfClass:[InputStateInputting class]]) {
        errorCallback();
        return YES;
    }

    if (!_bpmfReadingBuffer->isEmpty()) {
        errorCallback();
        return YES;
    }

    InputStateChoosingCandidate *candidateState = [self _buildCandidateStateFromInputtingState:(InputStateInputting *)[self buildInputtingState] useVerticalMode:NO];
    NSArray *candidates = candidateState.candidates;
    if (candidates.count == 0) {
        errorCallback();
        return YES;
    }

    auto nodeIter = _latestWalk.findNodeAt(self.actualCandidateCursorIndex);
    if (nodeIter == _latestWalk.nodes.cend()) {
        // Shouldn't happen.
        errorCallback();
        return true;
    }
    Formosa::Gramambular2::ReadingGrid::NodePtr currentNode = *nodeIter;

    size_t currentIndex = 0;
    if (!currentNode->isOverridden()) {
        // If the user never selects a candidate for the node, we start from the
        // first candidate, so the user has a chance to use the unigram with two or
        // more characters when type the tab key for the first time.
        //
        // In other words, if a user type two BPMF readings, but the score of seeing
        // them as two unigrams is higher than a phrase with two characters, the
        // user can just use the longer phrase by typing the tab key.
        InputStateCandidate *candidate = candidates[0];
        if (currentNode->reading() == candidate.reading.UTF8String && currentNode->value() == candidate.value.UTF8String) {
            // If the first candidate is the value of the current node, we use next
            // one.
            if (shiftIsHold) {
                currentIndex = candidates.count - 1;
            } else {
                currentIndex = 1;
            }
        }
    } else {
        for (InputStateCandidate *candidate : candidates) {
            if (currentNode->reading() == candidate.reading.UTF8String && currentNode->value() == candidate.value.UTF8String) {
                if (shiftIsHold) {
                    currentIndex == 0 ? currentIndex = candidates.count - 1 : currentIndex--;
                } else {
                    currentIndex++;
                }
                break;
            }
            currentIndex++;
        }
    }

    if (currentIndex >= candidates.count) {
        currentIndex = 0;
    }

    InputStateCandidate *candidate = candidates[currentIndex];
    size_t originalCursorIndex = _grid->cursor();
    [self fixNodeWithReading:candidate.reading value:candidate.value originalCursorIndex:originalCursorIndex useMoveCursorAfterSelectionSetting:NO];
    InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
    stateCallback(inputting);
    return YES;
}

- (BOOL)_handleEscWithState:(InputState *)state stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (![state isKindOfClass:[InputStateInputting class]]) {
        return NO;
    }

    BOOL escToClearInputBufferEnabled = Preferences.escToCleanInputBuffer;

    if (escToClearInputBufferEnabled) {
        // if the option is enabled, we clear everything including the composing
        // buffer, walked nodes and the reading.
        [self clear];
        InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
        stateCallback(empty);
    } else {
        // if reading is not empty, we cancel the reading; Apple's built-in
        // Zhuyin (and the erstwhile Hanin) has a default option that Esc
        // "cancels" the current composed character and revert it to
        // Bopomofo reading, in odds with the expectation of users from
        // other platforms

        if (!_bpmfReadingBuffer->isEmpty() || !_su3RawKeys.empty()) {
            _su3RawKeys.clear();
            _su3FlipAmbiguousLetter = false;
            _bpmfReadingBuffer->clear();
            if (!_grid->length()) {
                InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
                stateCallback(empty);
            } else {
                InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
                stateCallback(inputting);
            }
        }
    }
    return YES;
}

- (BOOL)_handleBackwardWithState:(InputState *)state input:(KeyHandlerInput *)input stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (![state isKindOfClass:[InputStateInputting class]]) {
        return NO;
    }

    if (!_bpmfReadingBuffer->isEmpty()) {
        errorCallback();
        stateCallback(state);
        return YES;
    }

    InputStateInputting *currentState = (InputStateInputting *)state;

    if (input.isShiftHold) {
        // Shift + left
        if (currentState.cursorIndex > 0) {
            if (Preferences.bopomofoFontAnnotationSupportEnabled) {
                currentState = [self _inputtingStateWithMarkingStateUnsupportedTooltip:currentState];
                errorCallback();
                stateCallback(currentState);
            } else {
                NSInteger previousPosition = [currentState.composingBuffer previousUtf16PositionFor:currentState.cursorIndex];
                InputStateMarking *marking = [[InputStateMarking alloc] initWithComposingBuffer:currentState.composingBuffer cursorIndex:currentState.cursorIndex markerIndex:previousPosition readings:[self _currentReadings]];
                marking.tooltipForInputting = currentState.tooltip;
                stateCallback(marking);
            }
        } else {
            errorCallback();
            stateCallback(state);
        }
    } else {
        if (_grid->cursor() > 0) {
            _grid->setCursor(_grid->cursor() - 1);
            InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
            stateCallback(inputting);
        } else {
            errorCallback();
            stateCallback(state);
        }
    }
    return YES;
}

- (BOOL)_handleForwardWithState:(InputState *)state input:(KeyHandlerInput *)input stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (![state isKindOfClass:[InputStateInputting class]]) {
        return NO;
    }

    if (!_bpmfReadingBuffer->isEmpty()) {
        errorCallback();
        stateCallback(state);
        return YES;
    }

    InputStateInputting *currentState = (InputStateInputting *)state;

    if (input.isShiftHold) {
        // Shift + Right
        if (currentState.cursorIndex < currentState.composingBuffer.length) {
            if (Preferences.bopomofoFontAnnotationSupportEnabled) {
                currentState = [self _inputtingStateWithMarkingStateUnsupportedTooltip:currentState];
                errorCallback();
                stateCallback(currentState);
            } else {
                NSInteger nextPosition = [currentState.composingBuffer nextUtf16PositionFor:currentState.cursorIndex];
                InputStateMarking *marking = [[InputStateMarking alloc] initWithComposingBuffer:currentState.composingBuffer cursorIndex:currentState.cursorIndex markerIndex:nextPosition readings:[self _currentReadings]];
                marking.tooltipForInputting = currentState.tooltip;
                stateCallback(marking);
            }
        } else {
            errorCallback();
            stateCallback(state);
        }
    } else {
        if (_grid->cursor() < _grid->length()) {
            _grid->setCursor(_grid->cursor() + 1);
            InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
            stateCallback(inputting);
        } else {
            errorCallback();
            stateCallback(state);
        }
    }

    return YES;
}

- (BOOL)_handleHomeWithState:(InputState *)state stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (![state isKindOfClass:[InputStateInputting class]]) {
        return NO;
    }

    if (!_bpmfReadingBuffer->isEmpty()) {
        errorCallback();
        stateCallback(state);
        return YES;
    }

    if (_grid->cursor()) {
        _grid->setCursor(0);
        InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
        stateCallback(inputting);
    } else {
        errorCallback();
        stateCallback(state);
    }

    return YES;
}

- (BOOL)_handleEndWithState:(InputState *)state stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (![state isKindOfClass:[InputStateInputting class]]) {
        return NO;
    }

    if (!_bpmfReadingBuffer->isEmpty()) {
        errorCallback();
        stateCallback(state);
        return YES;
    }

    if (_grid->cursor() != _grid->length()) {
        _grid->setCursor(_grid->length());
        InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
        stateCallback(inputting);
    } else {
        errorCallback();
        stateCallback(state);
    }

    return YES;
}

- (BOOL)_handleAbsorbedArrowKeyWithState:(InputState *)state stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (![state isKindOfClass:[InputStateInputting class]]) {
        return NO;
    }

    if (!_bpmfReadingBuffer->isEmpty()) {
        errorCallback();
    }
    stateCallback(state);
    return YES;
}

- (BOOL)_handleBackspaceWithState:(InputState *)state stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (![state isKindOfClass:[InputStateInputting class]]) {
        return NO;
    }

    if (_bpmfReadingBuffer->hasToneMarkerOnly()) {
        _bpmfReadingBuffer->clear();
    } else if (_bpmfReadingBuffer->isEmpty()) {
        if (_grid->cursor()) {
            _grid->deleteReadingBeforeCursor();
            [self _walk];
        } else {
            errorCallback();
            stateCallback(state);
            return YES;
        }
    } else {
        _bpmfReadingBuffer->backspace();
    }

    if (_bpmfReadingBuffer->isEmpty() && !_grid->length()) {
        InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
        stateCallback(empty);
    } else {
        InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
        stateCallback(inputting);
    }
    return YES;
}

- (BOOL)_handleDeleteWithState:(InputState *)state stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (![state isKindOfClass:[InputStateInputting class]]) {
        return NO;
    }

    if (_bpmfReadingBuffer->isEmpty()) {
        if (_grid->cursor() != _grid->length()) {
            _grid->deleteReadingAfterCursor();
            [self _walk];
            InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
            if (!inputting.composingBuffer.length) {
                InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
                stateCallback(empty);
            } else {
                stateCallback(inputting);
            }
        } else {
            errorCallback();
            stateCallback(state);
        }
    } else {
        errorCallback();
        stateCallback(state);
    }

    return YES;
}

- (NSString *)_currentBpmfReading
{
    NSArray *readings = [self _currentReadings];
    NSString *composingBuffer = [readings componentsJoinedByString:@"-"];
    return composingBuffer;
}

- (NSString *)_currentHtmlRuby
{
    std::string composed;
    for (const auto& node : _latestWalk.nodes) {
        std::string key = node->reading();
        std::replace(key.begin(), key.end(), '-', ' ');
        std::string value = node->value();

        // If a key starts with underscore, it is usually for a punctuation or a
        // symbol but not a Bopomofo reading, so we just ignore such case.
        if (key.rfind(std::string("_"), 0) == 0) {
            composed += value;
        } else {
            composed += "<ruby>";
            composed += value;
            composed += "<rp>(</rp><rt>" + key + "</rt><rp>)</rp>";
            composed += "</ruby>";
        }
    }
    return [NSString stringWithUTF8String:composed.c_str()];
}

- (NSString *)_currentBraille:(BrailleType)type
{
    NSMutableString *composingBuffer = [[NSMutableString alloc] init];
    for (const auto& node : _latestWalk.nodes) {
        std::string value = node->currentUnigram().value();
        std::string reading = node->reading();
        if (reading[0] == '_') {
            NSString *punctuation = [[NSString alloc] initWithUTF8String:value.c_str()];
            NSString *converted = [BopomofoBrailleConverter convertFromBopomofo:punctuation type:type];
            [composingBuffer appendString:converted];
        } else {
            std::string delimiter = "-";
            size_t pos = 0;
            std::string token;
            while ((pos = reading.find(delimiter)) != std::string::npos) {
                token = reading.substr(0, pos);
                NSString *tokenString = [[NSString alloc] initWithUTF8String:token.c_str()];
                NSString *converted = [BopomofoBrailleConverter convertFromBopomofo:tokenString type:type];
                [composingBuffer appendString:converted];
                reading.erase(0, pos + delimiter.length());
            }
            NSString *tokenString = [[NSString alloc] initWithUTF8String:reading.c_str()];
            NSString *converted = [BopomofoBrailleConverter convertFromBopomofo:tokenString type:type];
            [composingBuffer appendString:converted];
        }
    }
    return composingBuffer;
}

- (NSString *)_currentHanyuPinyin
{
    NSMutableArray *array = [[NSMutableArray alloc] init];
    for (const auto& node : _latestWalk.nodes) {
        std::string key = node->reading();
        std::string value = node->value();

        if (key.rfind(std::string("_"), 0) == 0) {
            [array addObject:[NSString stringWithUTF8String:value.c_str()]];
        } else {
            size_t start = 0, end;
            std::string delimiter = "-";
            while ((end = key.find(delimiter, start)) != std::string::npos) {
                auto component = key.substr(start, end - start);
                Formosa::Mandarin::BopomofoSyllable syllable = Formosa::Mandarin::BopomofoSyllable::FromComposedString(component);
                std::string hanyuPinyin = syllable.HanyuPinyinString(false, false);
                [array addObject:[NSString stringWithUTF8String:hanyuPinyin.c_str()]];
                start = end + 1;
            }
            auto component = key.substr(start);
            Formosa::Mandarin::BopomofoSyllable syllable = Formosa::Mandarin::BopomofoSyllable::FromComposedString(component);
            std::string hanyuPinyin = syllable.HanyuPinyinString(false, false);
            [array addObject:[NSString stringWithUTF8String:hanyuPinyin.c_str()]];
        }
    }
    return [array componentsJoinedByString:@""];
}

- (BOOL)_handleEnterWithState:(InputState *)state stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (![state isKindOfClass:[InputStateInputting class]]) {
        return NO;
    }

    [self clear];

    InputStateInputting *current = (InputStateInputting *)state;
    NSString *composingBuffer = current.composingBuffer;
    InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:composingBuffer];
    stateCallback(committing);
    InputStateEmpty *empty = [[InputStateEmpty alloc] init];
    stateCallback(empty);
    return YES;
}

- (BOOL)_handlePunctuation:(std::string)customPunctuation state:(InputState *)state usingVerticalMode:(BOOL)useVerticalMode stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (!_languageModel->hasUnigrams(customPunctuation)) {
        return NO;
    }

    if (Preferences.repeatedPunctuationToSelectCandidateEnabled) {
        size_t prefixCursorIndex = _grid->cursor();
        size_t actualPrefixCursorIndex = prefixCursorIndex > 0 ? prefixCursorIndex - 1 : 0;
        size_t accumulatedCursor = 0;
        auto nodeIter = _latestWalk.findNodeAt(actualPrefixCursorIndex, &accumulatedCursor);
        if (nodeIter != _latestWalk.nodes.cend()) {
            Formosa::Gramambular2::ReadingGrid::NodePtr currentNode = *nodeIter;
            if (currentNode != nullptr && currentNode->reading() == customPunctuation) {
                auto candidates = _grid->candidatesAt(actualPrefixCursorIndex);
                if (candidates.size() > 1) {
                    if (Preferences.selectPhraseAfterCursorAsCandidate) {
                        _grid->setCursor(actualPrefixCursorIndex);
                    }
                    [self _handleTabState:state shiftIsHold:NO stateCallback:stateCallback errorCallback:errorCallback];
                    _grid->setCursor(prefixCursorIndex);
                    stateCallback([self buildInputtingState]);
                    return YES;
                }
            }
        }
    }

    if (_bpmfReadingBuffer->isEmpty()) {
        _grid->insertReading(customPunctuation);
        [self _walk];
    } else { // If there is still unfinished bpmf reading, ignore the punctuation
        errorCallback();
        stateCallback(state);
        return YES;
    }

    InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
    stateCallback(inputting);

    if (_inputMode == InputModeBopomofo && Preferences.associatedPhrasesEnabled) {
        [self handleAssociatedPhraseWithState:(InputStateInputting *)inputting useVerticalMode:useVerticalMode stateCallback:stateCallback errorCallback:errorCallback autoTriggered:YES maxCandidateCount:0];
    } else if (_inputMode == InputModePlainBopomofo && _bpmfReadingBuffer->isEmpty()) {
        InputStateChoosingCandidate *candidateState = [self _buildCandidateStateFromInputtingState:(InputStateInputting *)[self buildInputtingState] useVerticalMode:useVerticalMode];

        if (candidateState.candidates.count == 1) {
            [self clear];
            InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:candidateState.candidates.firstObject.value];
            stateCallback(committing);
            InputStateEmpty *empty = [[InputStateEmpty alloc] init];
            stateCallback(empty);
        } else {
            stateCallback(candidateState);
        }
    }
    return YES;
}

- (BOOL)_handleMarkingState:(InputStateMarking *)state
                      input:(KeyHandlerInput *)input
              stateCallback:(void (^)(InputState *))stateCallback
              errorCallback:(void (^)(void))errorCallback
{
    UniChar charCode = input.charCode;

    if (charCode == 27) {
        InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
        stateCallback(inputting);
        return YES;
    }

    // Enter
    if (charCode == 13) {
        if (![self.delegate keyHandler:self didRequestWriteUserPhraseWithState:state]) {
            errorCallback();
            return YES;
        }
        InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
        stateCallback(inputting);
        return YES;
    }

    // Dictionary look up
    if ([input.inputText isEqualToString:@"?"]) {
        if (state.markedRange.length > 0) {
            InputStateSelectingDictionary *newState = [[InputStateSelectingDictionary alloc] initWithPreviousState:state selectedString:state.selectedText selectedIndex:0];
            stateCallback(newState);
            return YES;
        }
    }

    // Shift + left
    if ((input.isCursorBackward || input.emacsKey == McBopomofoEmacsKeyBackward)
        && (input.isShiftHold)) {
        NSUInteger index = state.markerIndex;
        if (index > 0) {
            index = [state.composingBuffer previousUtf16PositionFor:index];
            InputStateMarking *marking = [[InputStateMarking alloc] initWithComposingBuffer:state.composingBuffer cursorIndex:state.cursorIndex markerIndex:index readings:state.readings];
            marking.tooltipForInputting = state.tooltipForInputting;

            if (marking.markedRange.length == 0) {
                InputState *inputting = [marking convertToInputting];
                stateCallback(inputting);
            } else {
                stateCallback(marking);
            }
        } else {
            errorCallback();
            stateCallback(state);
        }
        return YES;
    }

    // Shift + Right
    if ((input.isCursorForward || input.emacsKey == McBopomofoEmacsKeyForward)
        && (input.isShiftHold)) {
        NSUInteger index = state.markerIndex;
        if (index < state.composingBuffer.length) {
            index = [state.composingBuffer nextUtf16PositionFor:index];
            InputStateMarking *marking = [[InputStateMarking alloc] initWithComposingBuffer:state.composingBuffer cursorIndex:state.cursorIndex markerIndex:index readings:state.readings];
            marking.tooltipForInputting = state.tooltipForInputting;
            if (marking.markedRange.length == 0) {
                InputState *inputting = [marking convertToInputting];
                stateCallback(inputting);
            } else {
                stateCallback(marking);
            }
        } else {
            errorCallback();
            stateCallback(state);
        }
        return YES;
    }
    return NO;
}

- (BOOL)_handleCandidateState:(InputState *)state
                        input:(KeyHandlerInput *)input
                stateCallback:(void (^)(InputState *))stateCallback
                errorCallback:(void (^)(void))errorCallback;
{
    NSString *inputText = input.inputText;
    UniChar charCode = input.charCode;
    CKCandidateController *gCurrentCandidateController = [self.delegate candidateControllerForKeyHandler:self];

    if ([state isKindOfClass:[InputStateAssociatedPhrases class]] &&
        [(InputStateAssociatedPhrases *)state autoTriggered]
        ) {
        if (input.isTab) {
            InputStateAssociatedPhrases *exapneded = [(InputStateAssociatedPhrases *)state toggleWithAutoTriggered:NO];
            stateCallback(exapneded);
            return YES;
        }
        if (input.isShiftHold && (charCode == 13 || input.isEnter)) {
            [self.delegate keyHandler:self didSelectCandidateAtIndex:gCurrentCandidateController.selectedCandidateIndex candidateController:gCurrentCandidateController];
            return YES;
        }
        return NO;
    }


    if ([state isKindOfClass:[InputChoosingPunctuationList class]]) {
        if ([input.inputText isEqualToString:@"`"]) {
            if (Preferences.selectPhraseAfterCursorAsCandidate) {
                _grid->deleteReadingAfterCursor();
            } else {
                _grid->deleteReadingBeforeCursor();
            }
            [self _walk];
            if (_grid->length()) {
                [self handleForceCommitWithStateCallback:stateCallback];
            } else {
                InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
                stateCallback(empty);
            }
            InputStateSelectingFeature *selectingFeature = [[InputStateSelectingFeature alloc] init];
            stateCallback(selectingFeature);
            return YES;
        }

        std::string key = "_punctuation_list_" + std::string(input.inputText.UTF8String);
        if (_languageModel->hasUnigrams(key)) {
            if (Preferences.selectPhraseAfterCursorAsCandidate) {
                _grid->deleteReadingAfterCursor();
            } else {
                _grid->deleteReadingBeforeCursor();
            }
            _grid->insertReading(key);
            [self _walk];
            if (_inputMode == InputModePlainBopomofo) {
                InputStateChoosingCandidate *candidateState = [self _buildCandidateStateFromInputtingState:(InputStateInputting *)[self buildInputtingState] useVerticalMode:input.useVerticalMode];
                if (candidateState.candidates.count == 1) {
                    [self clear];
                    InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:candidateState.candidates.firstObject.value];
                    stateCallback(committing);
                    InputStateEmpty *empty = [[InputStateEmpty alloc] init];
                    stateCallback(empty);
                } else {
                    stateCallback(candidateState);
                }
            } else {
                InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
                stateCallback(inputting);
            }
            return YES;
        }
    }

    BOOL cancelCandidateKey = (charCode == 27) || (charCode == 8) || input.isDelete;

    BOOL isCursorMovingLeft = NO;
    BOOL isCursorMovingRight = NO;

    if ([state isKindOfClass:[InputChoosingPunctuationList class]]) {
        // Not allowed to move the cursor in the punctuation list mode.
        isCursorMovingLeft = NO;
        isCursorMovingRight = NO;
    } else if (input.isShiftHold) {
        isCursorMovingLeft = input.isLeft;
        isCursorMovingRight = input.isRight;
    } else {
        switch (Preferences.allowMovingCursorWhenChoosingCandidates) {
        case MovingCursorKeyUseJK:
            isCursorMovingLeft = [input.inputText isEqualToString:@"j"];
            isCursorMovingRight = [input.inputText isEqualToString:@"k"];
            break;
        case MovingCursorKeyUseHL:
            isCursorMovingLeft = [input.inputText isEqualToString:@"h"];
            isCursorMovingRight = [input.inputText isEqualToString:@"l"];
            break;
        default:
            break;
        }
    }

    if ([state isKindOfClass:[InputStateChoosingCandidate class]] && (isCursorMovingLeft || isCursorMovingRight)) {
        if (isCursorMovingLeft) {
            size_t cursor = _grid->cursor();
            if (cursor > 0) {
                cursor--;
                _grid->setCursor(cursor);
            } else {
                errorCallback();
                return YES;
            }
        } else if (isCursorMovingRight) {
            size_t cursor = _grid->cursor();
            if (cursor < _grid->length()) {
                cursor++;
                _grid->setCursor(cursor);
            } else {
                errorCallback();
                return YES;
            }
        }
        InputState *newState = [self _buildCandidateStateFromInputtingState:(InputStateInputting *)[self buildInputtingState] useVerticalMode:[(InputStateChoosingCandidate *)state useVerticalMode]];
        stateCallback(newState);
        return YES;
    }

    NSArray *invalidPrefixArray = @[
        @"_half_punctuation_",
        @"_ctrl_punctuation_",
        @"_letter_",
        @"_number_",
        @"_punctuation_",
    ];

    if (_inputMode == InputModeBopomofo && [state isKindOfClass:[InputStateChoosingCandidate class]]) {
        BOOL isPlusKey = [input.inputText isEqualToString:@"="] || [input.inputText isEqualToString:@"+"];
        BOOL isMinusKey = [input.inputText isEqualToString:@"-"] || [input.inputText isEqualToString:@"_"];
        if (isPlusKey || isMinusKey) {
            InputStateChoosingCandidate *currentState = (InputStateChoosingCandidate *)state;
            NSInteger index = gCurrentCandidateController.selectedCandidateIndex;
            InputStateCandidate *candidate = currentState.candidates[index];
            NSString *reading = candidate.reading;

            // The vlalue of a candidate might be an expanced input macro, and
            // we should not let the users to boost or exclude such candidates.
            //
            // In other words, we should forbid the candidates whose value
            // is not equal to the raw value.
            if (![candidate.value isEqualToString:candidate.rawValue]) {
                return YES;
            }

            for (NSString *invalidPrefix in invalidPrefixArray) {
                if ([reading hasPrefix:invalidPrefix]) {
                    errorCallback();
                    return YES;
                }
            }
            if ([reading containsString:@"-"] == NO) {
                errorCallback();
                return YES;
            }

            __weak __typeof__(self) weakSelf = self;
            NSMutableArray *entries = [[NSMutableArray alloc] init];
            NSString *title = @"";
            if (isPlusKey) {
                void (^callback)(void) = ^{
                    __strong __typeof(weakSelf) strongSelf = weakSelf;
                    if (!strongSelf) {
                        return;
                    }
                    [strongSelf.delegate keyHandler:strongSelf didRequestBoostScoreForPhrase:candidate.value reading:reading];
                    [strongSelf.delegate keyHandlerDidRequestReloadLanguageModel:strongSelf];
                    [strongSelf _walk];
                    InputStateInputting *inputting = (InputStateInputting *)[strongSelf buildInputtingState];
                    stateCallback(inputting);
                };
                InputStateCustomMenuEntry *boost = [[InputStateCustomMenuEntry alloc] initWithTitle:NSLocalizedString(@"Boost", @"") callback: callback];
                [entries addObject:boost];
                title = [NSString stringWithFormat:NSLocalizedString(@"Do you want to boost the score of the phrase \"%@\"?", @""), candidate.value];
            } else if (isMinusKey) {
                void (^callback)(void) = ^{
                    __strong __typeof(weakSelf) strongSelf = weakSelf;
                    if (!strongSelf) {
                        return;
                    }
                    [strongSelf.delegate keyHandler:strongSelf didRequestExcludePhrase:candidate.value reading:reading];
                    [strongSelf.delegate keyHandlerDidRequestReloadLanguageModel:strongSelf];
                    [strongSelf _walk];
                    InputStateInputting *inputting = (InputStateInputting *)[strongSelf buildInputtingState];
                    stateCallback(inputting);
                };
                InputStateCustomMenuEntry *exclude = [[InputStateCustomMenuEntry alloc] initWithTitle:NSLocalizedString(@"Exclude", @"") callback:callback];
                [entries addObject:exclude];
                title = [NSString stringWithFormat:NSLocalizedString(@"Do you want to exclude the phrase \"%@\"?", @""), candidate.value];
            }
            void (^cancalCallback)(void) = ^{
                stateCallback(currentState);
                gCurrentCandidateController.selectedCandidateIndex = index;
            };
            InputStateCustomMenuEntry *cancel = [[InputStateCustomMenuEntry alloc] initWithTitle:NSLocalizedString(@"Cancel", @"") callback:cancalCallback];
            [entries addObject:cancel];

            InputStateCustomMenu *confirm = [[InputStateCustomMenu alloc] initWithComposingBuffer:[currentState composingBuffer] cursorIndex:[currentState cursorIndex] title:title entries:entries previousState:currentState selectedIndex:index];
            stateCallback(confirm);
            return YES;
        }
    }

    // Handle "?" question mark
    if (_inputMode == InputModeBopomofo && [input.inputText isEqualToString:@"?"]) {
        if ([state isKindOfClass:[InputStateShowingCharInfo class]] ||
            [state isKindOfClass:[InputStateSelectingDictionary class]]) {
            cancelCandidateKey = YES;
        } else if ([state isKindOfClass:[InputStateChoosingCandidate class]]) {
            InputStateChoosingCandidate *currentState = (InputStateChoosingCandidate *)state;
            NSInteger index = gCurrentCandidateController.selectedCandidateIndex;
            InputStateCandidate *candidate = currentState.candidates[index];
            NSString *reading = candidate.reading;
            for (NSString *invalidPrefix in invalidPrefixArray) {
                if ([reading hasPrefix:invalidPrefix]) {
                    errorCallback();
                    return YES;
                }
            }

            NSString *selectedPhrase = candidate.displayText;
            InputStateSelectingDictionary *newState = [[InputStateSelectingDictionary alloc] initWithPreviousState:currentState selectedString:selectedPhrase selectedIndex:index];
            stateCallback(newState);
            return YES;
        } else if ([state isKindOfClass:[InputStateAssociatedPhrases class]]) {
            if ([(InputStateAssociatedPhrases *)state autoTriggered]) {
                return NO;
            }
        }
    }

    if (cancelCandidateKey) {
        if ([state isKindOfClass:[InputStateShowingCharInfo class]]) {
            InputStateShowingCharInfo *current = (InputStateShowingCharInfo *)state;
            NSInteger selectedIndex = current.previousState.selectedIndex;
            InputStateNotEmpty *newState = current.previousState.previousState;
            stateCallback(newState);
            gCurrentCandidateController = [self.delegate candidateControllerForKeyHandler:self];
            gCurrentCandidateController.selectedCandidateIndex = selectedIndex;
        } else if ([state isKindOfClass:[InputStateSelectingDictionary class]]) {
            InputStateSelectingDictionary *current = (InputStateSelectingDictionary *)state;
            NSInteger selectedIndex = current.selectedIndex;
            InputStateNotEmpty *newState = current.previousState;
            stateCallback(newState);
            gCurrentCandidateController = [self.delegate candidateControllerForKeyHandler:self];
            gCurrentCandidateController.selectedCandidateIndex = selectedIndex;
        } else if ([state isKindOfClass:[InputStateCustomMenu class]]) {
            InputStateCustomMenu *current = (InputStateCustomMenu *)state;
            NSInteger selectedIndex = current.selectedIndex;
            InputStateNotEmpty *newState = current.previousState;
            stateCallback(newState);
            gCurrentCandidateController = [self.delegate candidateControllerForKeyHandler:self];
            gCurrentCandidateController.selectedCandidateIndex = selectedIndex;
        } else if ([state isKindOfClass:[InputStateSelectingFeature class]]) {
            [self clear];
            InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
            stateCallback(empty);
        } else if ([state isKindOfClass:[InputStateAssociatedPhrases class]]) {
            if ([(InputStateAssociatedPhrases *)state autoTriggered]) {
                return NO;
            }

            InputStateAssociatedPhrases *current = (InputStateAssociatedPhrases *)state;
            NSInteger selectedIndex = current.selectedIndex;
            InputStateNotEmpty *newState = current.previousState;
            stateCallback(newState);
            gCurrentCandidateController = [self.delegate candidateControllerForKeyHandler:self];
            gCurrentCandidateController.selectedCandidateIndex = selectedIndex;
        } else if ([state isKindOfClass:[InputStateAssociatedPhrasesPlain class]]) {
            [self clear];
            InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
            stateCallback(empty);
        } else if (_inputMode == InputModePlainBopomofo) {
            [self clear];
            InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
            stateCallback(empty);
        } else if ([state isKindOfClass:[InputChoosingPunctuationList class]]) {
            if (Preferences.selectPhraseAfterCursorAsCandidate) {
                _grid->deleteReadingAfterCursor();
            } else {
                _grid->deleteReadingBeforeCursor();
            }

            if (_grid->length() == 0) {
                [self clear];
                InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
                stateCallback(empty);
            } else {
                [self _walk];
                InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
                stateCallback(inputting);
            }
        } else if ([state isKindOfClass:[InputStateChoosingCandidate class]]) {
            size_t originalCursorIndex = ((InputStateChoosingCandidate *)state).originalCursorIndex;
            _grid->setCursor(originalCursorIndex);
            InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
            stateCallback(inputting);
        } else {
            InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
            stateCallback(inputting);
        }
        // Note:  We do not need to handle cancel key for Number Input state here.
        return YES;
    }

    if (gCurrentCandidateController && input.isTab &&
        !input.isControlHold && !input.isOptionHold && !input.isCommandHold) {
        CKCandidateNavigation navigation = input.isShiftHold
            ? CKCandidateNavigationItemBackward : CKCandidateNavigationItemForward;
        if (![gCurrentCandidateController navigate:navigation]) {
            errorCallback();
        }
        return YES;
    }

    if (charCode == 13 || input.isEnter) {

        if ([state isKindOfClass:[InputStateNumber class]]) {
            InputStateNumber *numberState = (InputStateNumber *)state;
            NSUInteger index = gCurrentCandidateController ? gCurrentCandidateController.selectedCandidateIndex : 0;
            NSString *candidate = [numberState.candidates objectAtIndex:index];
            InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:candidate];
            stateCallback(committing);
            InputStateEmpty *empty = [[InputStateEmpty alloc] init];
            stateCallback(empty);
            return YES;
        }

        if ([state isKindOfClass:[InputStateIcuTransform class]]) {
            InputStateIcuTransform *transformState = (InputStateIcuTransform *)state;
            NSUInteger index = gCurrentCandidateController ? gCurrentCandidateController.selectedCandidateIndex : 0;
            NSString *candidate = [transformState.candidates objectAtIndex:index];
            InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:candidate];
            stateCallback(committing);
            InputStateEmpty *empty = [[InputStateEmpty alloc] init];
            stateCallback(empty);
            return YES;
        }

        // Find associated phrases from the chosen candidate.

        if (Preferences.shiftEnterEnabled &&
            _inputMode == InputModeBopomofo &&
            input.isShiftHold &&
            [state isKindOfClass:[InputStateChoosingCandidate class]]) {
            InputStateChoosingCandidate *current = (InputStateChoosingCandidate *)state;
            NSInteger selectedCandidateIndex = gCurrentCandidateController.selectedCandidateIndex;
            InputStateCandidate *candidate = current.candidates[selectedCandidateIndex];
            NSString *prefixReading = candidate.reading;
            NSString *prefixValue = candidate.value;

            BuildAssociatedPhraseParams *params = [[BuildAssociatedPhraseParams alloc] init];
            params.previousState = current;
            params.prefixCursorIndex = [self computeActualCursorIndex:current.originalCursorIndex];
            params.reading = prefixReading;
            params.value = prefixValue;
            params.candidateIndex = 0;
            params.useVerticalMode = current.useVerticalMode;
            params.autoTriggered = NO;
            InputState *newState = [self buildAssociatedPhraseStateWithParams:params];
            if (newState) {
                stateCallback(newState);
            } else {
                errorCallback();
            }
            return YES;
        }
        if ([state isKindOfClass:[InputStateAssociatedPhrasesPlain class]]) {
            [self clear];
            InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
            stateCallback(empty);
            return YES;
        }

        [self.delegate keyHandler:self didSelectCandidateAtIndex:gCurrentCandidateController.selectedCandidateIndex candidateController:gCurrentCandidateController];
        return YES;
    }

    BOOL isPageDown = charCode == 32 || input.isPageDown || input.emacsKey == McBopomofoEmacsKeyNextPage;
    BOOL isPageUp = input.isPageUp;
    switch (Preferences.allowMovingCursorWhenChoosingCandidates) {
    case MovingCursorKeyUseJK:
        isPageDown = isPageDown || [input.inputText isEqualToString:@"l"];
        isPageUp = isPageUp || [input.inputText isEqualToString:@"h"];
        break;
    case MovingCursorKeyUseHL:
        isPageDown = isPageDown || [input.inputText isEqualToString:@"k"];
        isPageUp = isPageUp || [input.inputText isEqualToString:@"j"];
        break;
    default:
        break;
    }

    if (isPageDown) {
        if (![gCurrentCandidateController navigate:CKCandidateNavigationPageDown]) {
            errorCallback();
        }
        return YES;
    }

    if (isPageUp) {
        if (![gCurrentCandidateController navigate:CKCandidateNavigationPageUp]) {
            errorCallback();
        }
        return YES;
    }

    NSInteger candidateCount = 0;
    if ([state conformsToProtocol:@protocol(CandidateProvider)]) {
        candidateCount = ((id<CandidateProvider>)state).candidateCount;
    }


    if (input.isLeft) {
        if (![gCurrentCandidateController navigate:CKCandidateNavigationLeft]) {
            errorCallback();
        }
        return YES;
    }

    if (input.emacsKey == McBopomofoEmacsKeyBackward) {
        BOOL updated = [gCurrentCandidateController highlightPreviousCandidate];
        if (!updated) {
            errorCallback();
        }
        return YES;
    }

    if (input.isRight) {
        if (![gCurrentCandidateController navigate:CKCandidateNavigationRight]) {
            errorCallback();
        }
        return YES;
    }

    if (input.emacsKey == McBopomofoEmacsKeyForward) {
        BOOL updated = [gCurrentCandidateController highlightNextCandidate];
        if (!updated) {
            errorCallback();
        }
        return YES;
    }

    if (input.isUp) {
        if (![gCurrentCandidateController navigate:CKCandidateNavigationUp]) {
            errorCallback();
        }
        return YES;
    }

    if (input.isDown) {
        if (![gCurrentCandidateController navigate:CKCandidateNavigationDown]) {
            errorCallback();
        }
        return YES;
    }

    if (input.isHome || input.emacsKey == McBopomofoEmacsKeyHome) {
        if (![gCurrentCandidateController navigate:CKCandidateNavigationHome]) {
            errorCallback();
        }

        return YES;
    }

    if (!candidateCount) {
        return NO;
    }

    if (input.isEnd || input.emacsKey == McBopomofoEmacsKeyEnd) {
        if (![gCurrentCandidateController navigate:CKCandidateNavigationEnd]) {
            errorCallback();
        }
        return YES;
    }

    BOOL useInputTextIgnoringModifiers = NO;
    if ([state isKindOfClass:[InputStateAssociatedPhrasesPlain class]] ||
        [state isKindOfClass:[InputStateNumber class]] ||
        [state isKindOfClass:[InputStateIcuTransform class]]) {
        useInputTextIgnoringModifiers = YES;
    } else if ([state isKindOfClass:[InputStateAssociatedPhrases class]]) {
        useInputTextIgnoringModifiers = [(InputStateAssociatedPhrases *)state autoTriggered];
    }

    if (useInputTextIgnoringModifiers) {
        if (!input.isShiftHold) {
            return NO;
        }
    }

    NSInteger index = NSNotFound;
    NSString *match;

    if (useInputTextIgnoringModifiers) {
        match = input.inputTextIgnoringModifiers;
    } else {
        match = inputText;
    }

    for (NSUInteger j = 0, c = gCurrentCandidateController.keyLabels.count; j < c; j++) {
        CKCandidateKeyLabel *label = gCurrentCandidateController.keyLabels[j];
        if ([match compare:label.key options:NSCaseInsensitiveSearch] == NSOrderedSame) {
            index = j;
            break;
        }
    }

    if (index != NSNotFound) {
        NSUInteger candidateIndex = [gCurrentCandidateController candidateIndexAtKeyLabelIndex:index];

        if (candidateIndex != NSUIntegerMax) {
            [self.delegate keyHandler:self didSelectCandidateAtIndex:candidateIndex candidateController:gCurrentCandidateController];
            return YES;
        }
    }

    if (useInputTextIgnoringModifiers) {
        return NO;
    }

    if (_inputMode == InputModePlainBopomofo) {
        std::string layout = [self _currentLayout];
        std::string punctuationNamePrefix;
        if (input.isControlHold) {
            punctuationNamePrefix = "_ctrl_punctuation_";
        } else if (Preferences.halfWidthPunctuationEnabled) {
            punctuationNamePrefix = "_half_punctuation_";
        } else {
            punctuationNamePrefix = "_punctuation_";
        }
        std::string customPunctuation = punctuationNamePrefix + layout + std::string(1, (char)charCode);
        std::string punctuation = punctuationNamePrefix + std::string(1, (char)charCode);

        BOOL shouldAutoSelectCandidate = _bpmfReadingBuffer->isValidKey((char)charCode) || _languageModel->hasUnigrams(customPunctuation) || _languageModel->hasUnigrams(punctuation);

        if (!shouldAutoSelectCandidate && (char)charCode >= 'A' && (char)charCode <= 'Z') {
            std::string letter = std::string("_letter_") + std::string(1, (char)charCode);
            if (_languageModel->hasUnigrams(letter)) {
                shouldAutoSelectCandidate = YES;
            }
        }

        if (shouldAutoSelectCandidate) {
            NSUInteger candidateIndex = [gCurrentCandidateController candidateIndexAtKeyLabelIndex:0];
            if (candidateIndex != NSUIntegerMax) {
                [self.delegate keyHandler:self didSelectCandidateAtIndex:candidateIndex candidateController:gCurrentCandidateController];
                [self clear];
                InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
                stateCallback(empty);
                [self handleInput:input state:empty stateCallback:stateCallback errorCallback:errorCallback];
            }
            return YES;
        }
    }

    errorCallback();
    return YES;
}

- (NSArray<NSString *> *)_candidatesForNumberString:(NSString *)number
{
    if (number.length == 0) {
        return @[];
    }
    NSMutableArray *array = [[NSMutableArray alloc] init];
    NSArray *composedCandidateArray = [NumberInputHelper candidateForNumberString:number];
    [array addObjectsFromArray:composedCandidateArray];
    std::string key = std::string("_number_") + std::string([number UTF8String]);
    if (_languageModel->hasUnigrams(key)) {
        auto unigrams = _languageModel->getUnigrams(key);
        for (auto unigram : unigrams) {
            NSString *candidate = [[NSString alloc] initWithUTF8String:unigram.value().c_str()];
            if (![array containsObject:candidate]) {
                /// Note: Roman numbers may conflict..
                [array addObject:candidate];
            }
        }
    }
    NSArray *components = [NumberInputHelper splitWithNumberString:number];
    NSString *intPart = components[0];
    NSString *decPart = components[1];
    NSString *suzhouNumber = [SuzhouNumbers generateWithIntPart:intPart decPart:decPart unit:@"[單位]" preferInitialVertical:YES];
    [array addObject:suzhouNumber];
    return array;
}


- (NSArray<NSString *> *)_candidatesForIcuTransformString:(NSString *)string
{
    if (string.length == 0) {
        return @[];
    }

    NSArray *transforms = @[
        NSStringTransformLatinToHiragana,
        NSStringTransformLatinToKatakana,
        NSStringTransformLatinToHangul,
        NSStringTransformLatinToThai,
        NSStringTransformLatinToGreek,
        @"Latin-Cyrillic",
        NSStringTransformLatinToArabic,
        NSStringTransformLatinToHebrew,
        @"Latin-Devanagari",
    ];

    NSMutableArray *array = [[NSMutableArray alloc] init];
    for (NSString *transform in transforms) {
        NSString *transformed = [string stringByApplyingTransform:transform reverse:NO];
        if (transformed && ![transformed isEqualToString:string] && ![array containsObject:transformed ]) {
            [array addObject:transformed];
        }
    }

    return array;
}


- (BOOL)_handleNumberState:(InputState *)state
                     input:(KeyHandlerInput *)input
             stateCallback:(void (^)(InputState *))stateCallback
             errorCallback:(void (^)(void))errorCallback;
{
    InputStateNumber *numberState = (InputStateNumber *)state;
    UniChar charCode = input.charCode;
    BOOL cancelKey = (charCode == 27);
    if (cancelKey) {
        InputStateEmpty *empty = [[InputStateEmpty alloc] init];
        stateCallback(empty);
        return YES;
    }
    if ((charCode == 8) || input.isDelete) {
        NSString *number = numberState.number;
        if (number.length > 0) {
            number = [number substringToIndex:number.length - 1];
        } else {
            errorCallback();
            return YES;
        }

        NSArray *candidates = [self _candidatesForNumberString:number];
        InputStateNumber *newState = [[InputStateNumber alloc] initWithNumber:number candidates:candidates];
        stateCallback(newState);
        return YES;
    }

    if (charCode >= '0' && charCode <= '9') {
        if (numberState.number.length > 20) {
            errorCallback();
            return YES;
        }

        NSString *appended = [NSString stringWithFormat:@"%@%c",
            numberState.number,
            charCode];
        NSArray *candidates = [self _candidatesForNumberString:appended];
        InputStateNumber *newState = [[InputStateNumber alloc] initWithNumber:appended candidates:candidates];
        stateCallback(newState);
        return YES;
    } else if (charCode == '.') {
        if ([numberState.number containsString:@"."]) {
            errorCallback();
            return YES;
        }
        if (numberState.number.length == 0 || numberState.number.length > 20) {
            errorCallback();
            return YES;
        }

        NSString *appended = [NSString stringWithFormat:@"%@%c",
            numberState.number,
            charCode];
        NSArray *candidates = [self _candidatesForNumberString:appended];
        InputStateNumber *newState = [[InputStateNumber alloc] initWithNumber:appended candidates:candidates];
        stateCallback(newState);
        return YES;
    }
    return NO;
}

- (BOOL)_handleIcuTansformState:(InputState *)state
                     input:(KeyHandlerInput *)input
             stateCallback:(void (^)(InputState *))stateCallback
             errorCallback:(void (^)(void))errorCallback
{
    InputStateIcuTransform *icuTransformState = (InputStateIcuTransform *)state;
    UniChar charCode = input.charCode;
    BOOL cancelKey = (charCode == 27);
    if (cancelKey) {
        InputStateEmpty *empty = [[InputStateEmpty alloc] init];
        stateCallback(empty);
        return YES;
    }
    if ((charCode == 8) || input.isDelete) {
        NSString *string = icuTransformState.string;
        if (string.length > 0) {
            string = [string substringToIndex:string.length - 1];
        } else {
            errorCallback();
            return YES;
        }

        NSArray *candidates = [self _candidatesForIcuTransformString:string];
        InputStateIcuTransform *newState = [[InputStateIcuTransform alloc] initWithString:string candidates:candidates];
        stateCallback(newState);
        return YES;
    }

    // We are determining whether the input is a candidate selection key. For
    // instance, when a user is inputting "RAMEN", the candidate window may
    // display:
    //
    // - Shift + 1: らねぶ
    // - Shift + 2: ラマン...
    //
    // If the user triggers "Shift + 1" in this context, the method should
    // return NO and defer handling to
    // `_handleCandidateState:input:stateCallback:errorCallback:`.

    if (input.isShiftHold) {
        NSString* match = input.inputTextIgnoringModifiers;
        CKCandidateController *gCurrentCandidateController = [self.delegate candidateControllerForKeyHandler:self];
        NSInteger index = NSNotFound;

        for (NSUInteger j = 0, c = gCurrentCandidateController.keyLabels.count; j < c; j++) {
            CKCandidateKeyLabel *label = gCurrentCandidateController.keyLabels[j];
            if ([match compare:label.key options:NSCaseInsensitiveSearch] == NSOrderedSame) {
                index = j;
                break;
            }
        }
        if (index != NSNotFound) {
            return NO;
        }
    }

    // This handler is expected to process ASCII characters only.
    if (charCode < 128 && isprint(charCode)) {
        if (icuTransformState.string.length > 100) {
            errorCallback();
            return YES;
        }
        NSString *appended = [NSString stringWithFormat:@"%@%c",
                              icuTransformState.string,
                              charCode];
        NSArray *candidates = [self _candidatesForIcuTransformString:appended];
        InputStateIcuTransform *newState = [[InputStateIcuTransform alloc] initWithString:appended candidates:candidates];
        stateCallback(newState);
        return YES;
    }
    return NO;
}

- (BOOL)_handleBig5State:(InputState *)state
                   input:(KeyHandlerInput *)input
           stateCallback:(void (^)(InputState *))stateCallback
           errorCallback:(void (^)(void))errorCallback;
{
    InputStateBig5 *bigs = (InputStateBig5 *)state;
    UniChar charCode = input.charCode;
    BOOL cancelKey = (charCode == 27);
    if (cancelKey) {
        InputStateEmpty *empty = [[InputStateEmpty alloc] init];
        stateCallback(empty);
        return YES;
    }

    if ((charCode == 8) || input.isDelete) {
        NSString *code = bigs.code;
        if (code.length > 0) {
            code = [code substringToIndex:code.length - 1];
        }
        InputStateBig5 *newState = [[InputStateBig5 alloc] initWithCode:code];
        stateCallback(newState);
        return YES;
    }

    if ((charCode >= '0' && charCode <= '9') || (charCode >= 'a' && charCode <= 'f')) {
        NSString *appended = [NSString stringWithFormat:@"%@%c", bigs.code, toupper(charCode)];
        if (appended.length == 4) {
            long big5Code = (long)strtol(appended.UTF8String, NULL, 16);
            char bytes[3] = { 0 };
            bytes[0] = (big5Code >> CHAR_BIT) & 0xff;
            bytes[1] = big5Code & 0xff;
            CFStringRef string = CFStringCreateWithCString(NULL, bytes, kCFStringEncodingBig5_HKSCS_1999);
            if (string == NULL) {
                errorCallback();
                InputStateEmpty *empty = [[InputStateEmpty alloc] init];
                stateCallback(empty);
                return YES;
            }

            InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:(__bridge NSString *)string];
            CFRelease(string);
            stateCallback(committing);
            InputStateEmpty *empty = [[InputStateEmpty alloc] init];
            stateCallback(empty);
        } else {
            InputStateBig5 *newState = [[InputStateBig5 alloc] initWithCode:appended];
            stateCallback(newState);
        }
        return YES;
    }

    errorCallback();
    return YES;
}

- (BOOL)handleAssociatedPhraseWithState:(InputStateInputting *)state
                        useVerticalMode:(BOOL)useVerticalMode
                          stateCallback:(void (^)(InputState *))stateCallback
                          errorCallback:(void (^)(void))errorCallback
                          autoTriggered:(BOOL)autoTriggered
                      maxCandidateCount:(size_t)maxCandidateCount
{
    size_t cursor = _grid->cursor();

    // We need to find the node *before* the cursor, so cursor must be >= 1.
    if (cursor < 1) {
        errorCallback();
        return YES;
    }

    // Find the selected node *before* the cursor.
    size_t prefixCursorIndex = cursor - 1;

    size_t endCursorIndex = 0;
    auto nodePtrIt = _latestWalk.findNodeAt(prefixCursorIndex, &endCursorIndex);
    if (nodePtrIt == _latestWalk.nodes.cend() || endCursorIndex == 0) {
        // Shouldn't happen.
        errorCallback();
        return YES;
    }

    // Validate that the value's codepoint count is the same as the number
    // of readings. This is a strict requirement for the associated phrases.
    std::vector<std::string> codepoints = McBopomofo::Split((*nodePtrIt)->value());
    std::vector<std::string> readings = McBopomofo::AssociatedPhrasesV2::SplitReadings((*nodePtrIt)->reading());
    if (codepoints.size() != readings.size()) {
        errorCallback();
        return YES;
    }

    if (endCursorIndex < readings.size()) {
        // Shouldn't happen.
        errorCallback();
        return YES;
    }

    // Try to find the longest associated phrase prefix. Suppose we have
    // a walk A-B-CD-EFGH and the cursor is between EFG and H. Our job is
    // to try the prefixes EFG, EF, and G to see which one yields a list
    // of possible associated phrases.
    //
    //             grid_->cursor()
    //                 |
    //                 v
    //     A-B-C-D-|EFG|H|
    //             ^     ^
    //             |     |
    //             |    endCursorIndex
    //           startCursorIndex
    //
    // In this case, the max prefix length is 3. This works because our
    // association phrases mechanism require that the node's codepoint
    // length and reading length (i.e. the spanning length) must be equal.
    //
    // And say if the prefix "FG" has associated phrases FGPQ, FGRST, and
    // the user later chooses FGRST, we will first override the FG node
    // again, essentially breaking that from E and H (the vertical bar
    // represents the cursor):
    //
    //     A-B-C-D-E'-FG|-H'
    //
    // And then we add the readings for the RST to the grid, and override
    // the grid at the cursor position with the value FGRST (and its
    // corresponding reading) again, so that the process is complete:
    //
    //     A-B-C-D-E'-FGRST|-H'
    //
    // Notice that after breaking FG from EFGH, the values E and H may
    // change due to a new walk, hence the notation E' and H'. We address
    // issue in pinNodeWithAssociatedPhrase() by making sure that the nodes
    // will be overridden with the values E and H.
    size_t startCursorIndex = endCursorIndex - readings.size();
    size_t prefixLength = cursor - startCursorIndex;
    size_t maxPrefixLength = prefixLength;
    for (; prefixLength > 0; --prefixLength) {
        size_t startIndex = maxPrefixLength - prefixLength;
        auto cpBegin = codepoints.cbegin();
        auto cpEnd = codepoints.cbegin();
        std::advance(cpBegin, startIndex);
        std::advance(cpEnd, maxPrefixLength);
        auto cpSlice = std::vector<std::string>(cpBegin, cpEnd);

        auto rdBegin = readings.cbegin();
        auto rdEnd = readings.cbegin();
        std::advance(rdBegin, startIndex);
        std::advance(rdEnd, maxPrefixLength);
        auto rdSlice = std::vector<std::string>(rdBegin, rdEnd);

        std::stringstream value;
        for (const std::string& cp : cpSlice) {
            value << cp;
        }

        NSString *combinedReading = @(McBopomofo::AssociatedPhrasesV2::CombineReadings(rdSlice).c_str());
        NSString *actualValue = @(value.str().c_str());
        BuildAssociatedPhraseParams *params = [[BuildAssociatedPhraseParams alloc] init];
        params.previousState = state;
        params.prefixCursorIndex = prefixCursorIndex;
        params.reading = combinedReading;
        params.value = actualValue;
        params.candidateIndex = 0;
        params.useVerticalMode = useVerticalMode;
        params.autoTriggered = autoTriggered;
        InputState *newState = [self buildAssociatedPhraseStateWithParams:params];
        if (newState) {
            stateCallback(newState);
            return YES;
        }
    }
    if (!autoTriggered) {
        errorCallback();
    }
    return YES;
}

#pragma mark - States Building

- (InputStateInputting *)buildInputtingState
{
    // To construct an Inputting state, we need to first retrieve the entire
    // composing buffer from the current grid, then split the composed string
    // into head and tail, so that we can insert the current reading (if
    // not-empty) between them.
    //
    // We'll also need to compute the UTF-8 cursor index. The idea here is we
    // use a "running" index that will eventually catch the cursor index in the
    // builder. The tricky part is that if the spanning length of the node that
    // the cursor is at does not agree with the actual codepoint count of the
    // node's value, we'll need to move the cursor at the end of the node to
    // avoid confusions.
    size_t runningCursor = 0; // spanning-length-based, like the builder cursor

    std::string composed;
    size_t builderCursor = _grid->cursor();
    size_t composedCursor = 0; // UTF-8 (so "byte") cursor per fcitx5 requirement.
    NSString *tooltip = @"";

    bool bopomofoAnnotationUsed = false;
    bool bopomofoAnnotationHasPUAs = false;
    bool bopomofoAnnotationHasVariants = false;

    for (const auto& node : _latestWalk.nodes) {
        std::string value = node->value();
        size_t composedValueLength = value.length();

        bool nodeHasBopomofoAnnotation = false;
        McBopomofo::VariantAnnotator::CombinedResult nodeAnnotationResult;
        if (!Preferences.bopomofoFontAnnotationSupportEnabled || _inputMode == InputModePlainBopomofo) {
            composed += value;
        } else if (!LanguageModelManager.variantAnnotator->loaded()) {
            composed += value;
        } else {
            size_t cpLen = McBopomofo::CodePointCount(value);
            if (cpLen != node->spanningLength()) {
                composed += value;
            } else {
                std::vector<std::string> characters = McBopomofo::Split(value);
                std::vector<std::string> readings = McBopomofo::AssociatedPhrasesV2::SplitReadings(node->reading());
                if (readings.size() != cpLen) {
                    composed += value;
                } else {
                    nodeAnnotationResult = LanguageModelManager.variantAnnotator->annotate(characters, readings);
                    nodeHasBopomofoAnnotation = true;
                    bopomofoAnnotationUsed = true;
                    bopomofoAnnotationHasPUAs |= nodeAnnotationResult.hasPUACodePoints;
                    bopomofoAnnotationHasVariants |= nodeAnnotationResult.hasVariantSelectors;
                    composed += nodeAnnotationResult.annotatedString;
                    composedValueLength = nodeAnnotationResult.annotatedString.length();
                }
            }
        }

        // No work if runningCursor has already caught up with builderCursor.
        if (runningCursor == builderCursor) {
            continue;
        }
        size_t readingLength = node->spanningLength();

        // Simple case: if the running cursor is behind, add the spanning length.
        if (runningCursor + readingLength <= builderCursor) {
            composedCursor += composedValueLength;
            runningCursor += readingLength;
            continue;
        }

        // The builder cursor is in the middle of the node.
        size_t distance = builderCursor - runningCursor;
        size_t valueCodePointCount = McBopomofo::CodePointCount(value);

        // The actual partial value's code point length is the shorter of the
        // distance and the value's code point count.
        size_t cpLen = std::min(distance, valueCodePointCount);
        std::string actualValue = McBopomofo::SubstringToCodePoints(value, cpLen);

        if (nodeHasBopomofoAnnotation) {
            composedCursor += nodeAnnotationResult.accumulatedStringLength[cpLen];
        } else {
            composedCursor += actualValue.length();
        }
        runningCursor += distance;

        // Create a tooltip to warn the user that their cursor is between two
        // readings (syllables) even if the cursor is not in the middle of a
        // composed string due to its being shorter than the number of readings.
        if (valueCodePointCount != readingLength) {
            // builderCursor is guaranteed to be > 0. If it was 0, we wouldn't even
            // reach here due to runningCursor having already "caught up" with
            // builderCursor. It is also guaranteed to be less than the size of the
            // builder's readings for the same reason: runningCursor would have
            // already caught up.
            const std::string& prevReading = _grid->readings()[builderCursor - 1];
            const std::string& nextReading = _grid->readings()[builderCursor];

            tooltip = [NSString stringWithFormat:NSLocalizedString(@"Cursor is between \"%@\" and \"%@\".", @""),
                @(prevReading.c_str()),
                @(nextReading.c_str())];
        }
    }

    if (bopomofoAnnotationUsed) {
        NSString *annotationTooltip = NSLocalizedString(@"Bopomofo annotation support on", @"");
        if (bopomofoAnnotationHasVariants && bopomofoAnnotationHasPUAs) {
            annotationTooltip = NSLocalizedString(@"Bopomofo annotation: variant selectors and PUA blocks in text", @"");
        } else if (bopomofoAnnotationHasVariants) {
            annotationTooltip = NSLocalizedString(@"Bopomofo annotation: variant selectors in text", @"");
        } else if (bopomofoAnnotationHasPUAs) {
            annotationTooltip = NSLocalizedString(@"Bopomofo annotation: PUA blocks in text", @"");
        }

        if ([tooltip length] > 0) {
            tooltip = [NSString stringWithFormat:@"%@ / %@", tooltip, annotationTooltip];
        } else {
            tooltip = annotationTooltip;
        }
    }

    std::string headStr = composed.substr(0, composedCursor);
    std::string tailStr = composed.substr(composedCursor, composed.length() - composedCursor);

    NSString *head = @(headStr.c_str());
    NSString *reading = !_su3RawKeys.empty() ? @(_su3RawKeys.c_str()) : @(_bpmfReadingBuffer->composedString().c_str());
    // Preview a Chinese candidate while retaining the original keys for editing.
    if (self.su3DeferConversion && !self.su3CodeContext && !_su3RawKeys.empty()) {
        std::string keys = _su3RawKeys;
        if (_su3PendingTone) keys.push_back(_su3PendingTone);
        bool preview = _su3PendingTone || (keys.size() >= 2 && !su3EnglishWord(keys) && ![self su3Completion]);
        if (preview && [self su3HasReading:keys]) {
            auto syllable = _bpmfReadingBuffer->keyboardLayout()->syllableFromKeySequence(keys);
            auto candidates = _languageModel->getUnigrams(syllable.composedString());
            if (!candidates.empty()) reading = @(candidates.front().value().c_str());
        }
    }
    NSString *tail = @(tailStr.c_str());
    NSString *composedText = [head stringByAppendingString:[reading stringByAppendingString:tail]];
    NSMutableString *casedText = [NSMutableString stringWithCapacity:composedText.length];
    for (NSUInteger index = 0; index < composedText.length;) {
        NSUInteger end = index;
        while (end < composedText.length && [composedText characterAtIndex:end] >= 'a' &&
               [composedText characterAtIndex:end] <= 'z') end++;
        if (end > index) {
            NSString *word = [composedText substringWithRange:NSMakeRange(index, end - index)];
            std::string spelling = su3EnglishSpelling(std::string(word.UTF8String));
            [casedText appendString:@(spelling.c_str())];
            index = end;
        } else {
            [casedText appendFormat:@"%C", [composedText characterAtIndex:index++]];
        }
    }
    composedText = casedText;
    NSMutableString *manualCase = [composedText mutableCopy];
    for (NSUInteger position : _su3ManualCapitals) {
        if (position < manualCase.length) {
            NSString *letter = [[manualCase substringWithRange:NSMakeRange(position, 1)] uppercaseString];
            [manualCase replaceCharactersInRange:NSMakeRange(position, 1) withString:letter];
        }
    }
    composedText = manualCase;
    NSInteger cursorIndex = head.length + reading.length;
    InputStateInputting *newState = [[InputStateInputting alloc] initWithComposingBuffer:composedText cursorIndex:cursorIndex];
    NSString *completion = [self su3Completion];
    if (_su3RawKeys.size() == 1 && _bpmfReadingBuffer->keyboardLayout()
            ->keySequenceFromSyllable(_bpmfReadingBuffer->keyboardLayout()
                ->syllableFromKeySequence(_su3RawKeys)) == _su3RawKeys) {
        newState.tooltip = [self su3MatchesEnglish] ? @"空白：英文 · Tab 切換中文" : @"空白：中文 · Tab 切換英文";
    } else {
        newState.tooltip = completion ? [@"Tab  " stringByAppendingString:completion] : tooltip;
    }
    if (_su3RawKeys.size() >= 2) {
        auto layout = _bpmfReadingBuffer->keyboardLayout();
        auto syllable = layout->syllableFromKeySequence(_su3RawKeys);
        if (completion) {
            newState.tooltip = [NSString stringWithFormat:@"%@   ⇥ Tab 補全", completion];
        } else if (layout->keySequenceFromSyllable(syllable) == _su3RawKeys) {
            NSString *action = [self su3MatchesEnglish] ? @"加聲調" : @"空白選中文";
            newState.tooltip = [NSString stringWithFormat:@"英文 %@   注音 %@   %@",
                                reading, @(syllable.composedString().c_str()), action];
        }
    }
    if (_su3RawKeys.empty()) {
        // Warm the ranking before the user opens the list. Never reorder a visible list.
        if (self.localPredictionProvider && _inputMode == InputModeBopomofo &&
            _bpmfReadingBuffer->isEmpty() && _grid->length() > 1) {
            size_t index = self.actualCandidateCursorIndex;
            if (_grid->readings()[index].find("_") != 0) {
                NSMutableArray<NSString *> *values = [NSMutableArray array];
                for (const auto& item : _grid->candidatesAt(index)) {
                    [values addObject:@(item.value.c_str())];
                    if (values.count == 24) break;
                }
                if (values.count > 1) {
                    [self.localPredictionProvider cachedPreferredCandidateFrom:values
                        precedingText:[self su3TextBeforeReading:index]];
                }
            }
        }
        NSString *continuation = [self su3ContinuationForText:composedText];
        if (continuation.length && !newState.tooltip.length) {
            newState.continuation = continuation;
            newState.tooltip = [NSString stringWithFormat:@"%@   ⇥ Tab 整句   ⌥→ 一詞", continuation];
        }
    }
    return newState;
}

- (void)_walk
{
    _latestWalk = _grid->walk();
}

- (InputStateChoosingCandidate *)_buildCandidateStateFromInputtingState:(InputStateInputting *)inputting useVerticalMode:(BOOL)useVerticalMode
{
    auto candidates = _grid->candidatesAt(self.actualCandidateCursorIndex);

    std::unordered_map<std::string, size_t> valueCountMap;
    for (const auto& c : candidates) {
        ++valueCountMap[c.value];
    }

    NSMutableArray *candidatesArray = [[NSMutableArray alloc] init];
    for (const auto& c : candidates) {
        std::string displayText = c.value;
        if (valueCountMap[displayText] > 1) {
            displayText += " (";
            std::string reading = c.reading;
            std::replace(reading.begin(), reading.end(), '-', ' ');
            displayText += reading;
            displayText += ")";
        }

        NSString *r = @(c.reading.c_str());
        NSString *v = @(c.value.c_str());
        NSString *rv = @(c.rawValue.c_str());
        NSString *dt = @(displayText.c_str());

        InputStateCandidate *candidate = [[InputStateCandidate alloc] initWithReading:r value:v displayText:dt rawValue:rv];
        [candidatesArray addObject:candidate];
    }

    NSDictionary *choice = [self su3ChoiceEndingAt:self.actualCandidateCursorIndex];
    if (choice) {
        NSUInteger index = [candidatesArray indexOfObjectPassingTest:^BOOL(InputStateCandidate *item, NSUInteger i, BOOL *stop) {
            return [item.reading isEqual:choice[@"reading"]] && [item.value isEqual:choice[@"value"]];
        }];
        if (index != NSNotFound && index > 0) {
            id item = candidatesArray[index];
            [candidatesArray removeObjectAtIndex:index];
            [candidatesArray insertObject:item atIndex:0];
        }
    } else if (self.localPredictionProvider && candidatesArray.count > 1) {
        NSMutableArray<NSString *> *candidateValues = [NSMutableArray arrayWithCapacity:candidatesArray.count];
        for (InputStateCandidate *candidate in candidatesArray) {
            [candidateValues addObject:candidate.value];
            if (candidateValues.count == 24) break;
        }
        NSString *precedingText = [self su3TextBeforeReading:self.actualCandidateCursorIndex];
        NSString *preferred = [self.localPredictionProvider cachedPreferredCandidateFrom:candidateValues precedingText:precedingText];
        NSUInteger preferredIndex = preferred ? [candidateValues indexOfObject:preferred] : NSNotFound;
        if (preferredIndex != NSNotFound && preferredIndex > 0) {
            id preferredCandidate = candidatesArray[preferredIndex];
            [candidatesArray removeObjectAtIndex:preferredIndex];
            [candidatesArray insertObject:preferredCandidate atIndex:0];
        }
    }

    InputStateChoosingCandidate *state = [[InputStateChoosingCandidate alloc] initWithComposingBuffer:inputting.composingBuffer cursorIndex:inputting.cursorIndex candidates:candidatesArray useVerticalMode:useVerticalMode];
    return state;
}

- (size_t)computeActualCursorIndex:(size_t)cursor
{
    // If the cursor is at the end, always return cursor - 1. Even though
    // ReadingGrid already handles this edge case, we want to use this value
    // consistently. UserOverrideModel also requires the cursor to be this
    // correct value.
    if (cursor == _grid->length() && cursor > 0) {
        return cursor - 1;
    }

    // ReadingGrid already makes the assumption that the cursor is always *at*
    // the reading location, and when selectPhraseAfterCursorAsCandidate is true
    // we don't need to do anything. Rather, it's when the flag is false (the
    // default value), that we want to decrement the cursor by one.
    if (!Preferences.selectPhraseAfterCursorAsCandidate && cursor > 0) {
        return cursor - 1;
    }

    return cursor;
}

- (NSInteger)actualCandidateCursorIndex
{
    return [self computeActualCursorIndex:_grid->cursor()];
}

- (NSInteger)cursorIndex
{
    size_t cursor = _grid->cursor();
    return cursor;
}

- (NSArray *)_currentReadings
{
    NSMutableArray *readingsArray = [[NSMutableArray alloc] init];
    std::vector<std::string> v = _grid->readings();
    for (const auto& reading : _grid->readings()) {
        [readingsArray addObject:@(reading.c_str())];
    }
    return readingsArray;
}

- (nullable InputState *)buildAssociatedPhrasePlainStateWithReading:(NSString *)reading
                                                              value:(NSString *)value
                                                    useVerticalMode:(BOOL)useVerticalMode;
{
    // Check if we need to convert the value back to TC.
    NSString *actualValue = value;
    BOOL scToTc = Preferences.chineseConversionEnabled && Preferences.chineseConversionStyle == ChineseConversionStyleModel;
    if (scToTc) {
        actualValue = [[OpenCCBridge sharedInstance] convertToTraditional:value];
    }

    std::string cppValue(actualValue.UTF8String);
    std::vector<std::string> readings = McBopomofo::AssociatedPhrasesV2::SplitReadings(std::string(reading.UTF8String));

    std::vector<McBopomofo::AssociatedPhrasesV2::Phrase> phrases = _languageModel->findAssociatedPhrasesV2(cppValue, readings);
    if (!phrases.empty()) {
        NSMutableArray<InputStateCandidate *> *array = [NSMutableArray array];
        for (const auto& phrase : phrases) {
            // AssociatedPhrasesV2::Phrase's value *contains* the prefix, hence this.
            std::string valueWithoutPrefix = phrase.value.substr(cppValue.length());

            // Ditto for reading; so we need to skip the prefix's readings.
            auto readingIter = phrase.readings.cbegin();
            for (auto ri = readings.cbegin(), re = readings.cend(); ri != re && readingIter != phrase.readings.cend(); ++ri) {
                ++readingIter;
                if (readingIter == phrase.readings.cend()) {
                    // Shouldn't happen; mark this as an invalid phrase.
                    continue;
                }
            }
            std::vector<std::string> readingsWithoutPrefix { readingIter, phrase.readings.cend() };
            std::string combinedReading = McBopomofo::AssociatedPhrasesV2::CombineReadings(readingsWithoutPrefix);

            NSString *candidateReading = @(combinedReading.c_str());
            NSString *candidateValue = @(valueWithoutPrefix.c_str());
            InputStateCandidate *candidate = [[InputStateCandidate alloc] initWithReading:candidateReading value:candidateValue displayText:candidateValue rawValue:candidateValue];
            [array addObject:candidate];
        }
        InputStateAssociatedPhrasesPlain *associatedPhrases = [[InputStateAssociatedPhrasesPlain alloc] initWithCandidates:array useVerticalMode:useVerticalMode];
        return associatedPhrases;
    }
    return nil;
}

- (nullable InputState *)buildAssociatedPhraseStateWithParams:(BuildAssociatedPhraseParams *)params
{
    BOOL scToTc = Preferences.chineseConversionEnabled && Preferences.chineseConversionStyle == ChineseConversionStyleModel;

    std::vector<std::string> splitReadings = McBopomofo::AssociatedPhrasesV2::SplitReadings(std::string(params.reading.UTF8String));
    NSString *actualValue = params.value;
    if (scToTc) {
        // The data is in Traditional Chinese, and so if ChineseConversionStyleModel is enabled, we need to convert the prefix back.
        actualValue = [[OpenCCBridge sharedInstance] convertToTraditional:actualValue];
    }
    std::string prefixValue(actualValue.UTF8String);
    std::vector<McBopomofo::AssociatedPhrasesV2::Phrase> phrases = _languageModel->findAssociatedPhrasesV2(prefixValue, splitReadings);

    if (phrases.empty()) {
        return nil;
    }

    NSMutableArray<InputStateCandidate *> *array = [NSMutableArray array];
    for (const auto& phrase : phrases) {
        std::string combinedReading = McBopomofo::AssociatedPhrasesV2::CombineReadings(phrase.readings);
        NSString *candidateReading = @(combinedReading.c_str());
        NSString *candidateValue = @(phrase.value.c_str());

        // Display text chops the prefix.
        std::string valueWithoutPrefix = phrase.value.substr(prefixValue.length());
        NSString *displayText = @(valueWithoutPrefix.c_str());

        // Follow the logic of ChineseConversionStyleModel, if enabled.
        if (scToTc) {
            candidateValue = [[OpenCCBridge sharedInstance] convertToSimplified:candidateValue];
            displayText = [[OpenCCBridge sharedInstance] convertToSimplified:displayText];
        }

        InputStateCandidate *candidate = [[InputStateCandidate alloc] initWithReading:candidateReading value:candidateValue displayText:displayText rawValue:candidateValue];
        [array addObject:candidate];
    }
    InputStateAssociatedPhrases *associatedPhrases = [[InputStateAssociatedPhrases alloc] initWithPreviousState:params.previousState prefixCursorIndex:params.prefixCursorIndex prefixReading:params.reading prefixValue:params.value selectedIndex:params.candidateIndex candidates:array useVerticalMode:params.useVerticalMode autoTriggered:params.autoTriggered];
    return associatedPhrases;
}

- (NSArray<NSString *> *)collectUserFileIssues
{
    NSMutableArray<NSString *> *array = [NSMutableArray array];

    std::vector<McBopomofo::McBopomofoLM::UserFileIssue> issues = _languageModel->getUserFileIssues();
    for (const auto& issue : issues) {
        NSMutableString *msg = [NSMutableString string];

        switch (issue.fileType) {
        case McBopomofo::McBopomofoLM::UserFileType::USER_PHRASES:
            [msg appendString:NSLocalizedString(@"User phrase file", "")];
            break;
        case McBopomofo::McBopomofoLM::UserFileType::EXCLUDED_PHRASES:
            [msg appendString:NSLocalizedString(@"Excluded phrase file", "")];
            break;
        case McBopomofo::McBopomofoLM::UserFileType::PHRASE_REPLACEMENT_MAP:
            [msg appendString:NSLocalizedString(@"Phrase replacement file", "")];
            break;
        default:
            // Shouldn't happen, and so the string is not localized.
            [msg appendString:@"Unknown user file"];
            break;
        }

        [msg appendFormat:@" (%@) ", [NSString stringWithUTF8String:issue.path.filename().c_str()]];
        [msg appendFormat:NSLocalizedString(@"line %lu: ", ""), issue.lineNumber];

        switch (issue.issueType) {
        case McBopomofo::McBopomofoLM::IssueType::MISSING_SECOND_COLUMN:
            [msg appendString:NSLocalizedString(@"Only one column was found.", "")];
            break;
        case McBopomofo::McBopomofoLM::IssueType::NULL_CHARACTER_IN_TEXT:
            [msg appendString:NSLocalizedString(@"Illegal NULL character was found.", "")];
            break;
        case McBopomofo::McBopomofoLM::IssueType::NO_ISSUE:
        default:
            // Shouldn't happen, and so the string is not localized.
            [msg appendString:@"Unknown issue."];
            break;
        }

        [array addObject:msg];
    }

    return array;
}

- (InputStateInputting *)_inputtingStateWithMarkingStateUnsupportedTooltip:(InputStateInputting *)state
{
    InputStateInputting *updatedState = [[InputStateInputting alloc] initWithComposingBuffer:state.composingBuffer cursorIndex:state.cursorIndex];
    updatedState.tooltip = NSLocalizedString(@"Cannot add new phrases when Bopomofo annotation is on", @"");
    return updatedState;
}

@end

@implementation BuildAssociatedPhraseParams
@synthesize previousState;
@synthesize prefixCursorIndex;
@synthesize reading;
@synthesize value;
@synthesize candidateIndex;
@synthesize useVerticalMode;
@synthesize autoTriggered;
@end
