import Foundation
import KabeCore
import KabeShader
import Testing

struct ShaderPreprocessorTests {
    func processor(_ files: [String: String] = [:]) -> ShaderPreprocessor {
        ShaderPreprocessor(vfs: CompositeVFS(mounts: [MemoryVFSMount(files: files.mapValues { Data($0.utf8) })]))
    }

    @Test func nestedIncludesCombosAndFunctionMacros() throws {
        let p = processor([
            "shaders/fx/main.frag": """
            // [COMBO] {"material":"Quality","combo":"QUALITY","type":"options","default":2,"options":[0,1,2]}
            #include "../shared/math.h"
            #include "COMMON.H"
            #if defined(QUALITY) && QUALITY >= 2
            #if 0
            bad_nested
            #elif !defined MISSING && 1+2*4==9
            uniform vec3 g_Color; // {"material":"color","type":"color","default":[1,0.5,0]}
            // [MATERIAL] {"uniform":"g_Gain","material":"gain","range":[0,4],"default":1.5}
            uniform float g_Gain;
            // [REQUIRE] {"extension":"derivatives"}
            result = ALIAS(
                DOUBLE(2), 3);
            #else
            bad_else
            #endif
            #elif QUALITY == 1
            medium
            #else
            low
            #endif
            """,
            "shaders/shared/math.h": """
            #pragma once
            #define SUM(a,b) ((a) + (b))
            #define ALIAS SUM
            #define DOUBLE(x) SUM(x,x)
            """,
            "shaders/common.h": """
            #include "shared/math.h"
            #ifndef NEVER
            header
            #endif
            """,
        ])
        let sh = try p.preprocess(path: "shaders/fx/main.frag")
        #expect(sh.combos["QUALITY"]?.type == "options")
        #expect(sh.combos["QUALITY"]?.defaultValue == 2)
        #expect(sh.materials["g_Color"]?["default"] == .array([.number(1), .number(0.5), .number(0)]))
        #expect(sh.materials["g_Gain"]?["range"] == .array([.number(0), .number(4)]))
        #expect(sh.requirements == [["extension": .string("derivatives")]])
        #expect(sh.source.contains("header"))
        #expect(sh.source.contains("result = ( ( ( ( 2 ) + ( 2 ) ) ) + ( 3 ) ) ;"))
        #expect(!sh.source.contains("bad_"))
        let variant = try p.preprocess(path: "shaders/fx/main.frag", combos: ["QUALITY": 1])
        #expect(variant.source.contains("medium"))
        #expect(variant.combos["QUALITY"]?.value == 1)
        #expect(variant.materials.isEmpty)
    }

    @Test func integerPrecedenceUndefAndShortCircuit() throws {
        let sh = try processor().preprocess(source: """
        #define N (0x10U / 02)
        #if (N < 9 && N <= 8 && N > -1 && N >= +8 && N != 7 && N - 8 == 0) || (0 / 0)
        a
        #endif
        #undef N
        #if 0 && (1 / 0)
        #error unreachable
        #elif !defined(N) && !N && ((1 << 3) | 1) == 9 && (1 ? 1 : 1/0)
        b
        #endif
        #define SELF SELF
        SELF
        """)
        #expect(sh.source.split(whereSeparator: \.isWhitespace) == ["a", "b", "SELF"])
    }

    @Test func malformedDirectivesAndIncludeCycles() {
        let p = processor(["shaders/cycle.h": "#include \"CYCLE.h\""])
        for bad in ["#include \"cycle.h\"", "#include \"missing\"", "#if 1", "#else", "#if 0\n#else\n#else\n#endif",
                    "#if (1 + )\n#endif", "#if 1/0\n#endif", "#define F(x) x\nF(1,2)", "#define M(x,x) 1", "/* unclosed"] {
            #expect(throws: (any Error).self) { try p.preprocess(source: bad) }
        }
    }

    @Test func commentsDoNotExpandOrExecute() throws {
        let p = processor()
        let sh = try p.preprocess(source: """
        /* begin
        #error hidden
        */ #define F(x) ((x) + \\
          1)
        int FOO = F(2); // F(99)
        """)
        #expect(sh.source == "int FOO = ( ( 2 ) + 1 ) ;")
    }

    @Test func guardedCycleTokenPastingAndStringification() throws {
        let p = processor([
            "shaders/shared/a.h": "#ifndef A_H\n#define A_H\n#include \"b.h\"\nfrom_a\n#endif",
            "shaders/shared/b.h": "#ifndef B_H\n#define B_H\n#include \"a.h\"\nfrom_b\n#endif",
        ])
        let sh = try p.preprocess(source: """
        #define QUOTE(x) #x
        #define JOIN(a,b) a ## b
        #define SLOT(n) JOIN(g_Texture,n)
        #define N 15
        #define CALL(fn,...) fn(__VA_ARGS__)
        #include QUOTE(shared/a.h)
        CALL(texSample2D,SLOT(N),uv)
        QUOTE(a +  b.c)
        """)
        #expect(sh.source.contains("from_b\nfrom_a"))
        #expect(sh.source.contains("texSample2D ( g_Texture15 , uv )"))
        #expect(sh.source.contains("\"a + b.c\""))
    }
}
