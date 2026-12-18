// 只用编码/解码所需的核心头，绕开 sbooth 包的 umbrella（它把 opusfile.h 也拉进来，
// 而那个头依赖 ogg，包里没带 ogg 头，import opus 会直接编不过）。
#import <opus/opus.h>
