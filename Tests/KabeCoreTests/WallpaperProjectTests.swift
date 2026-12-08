import XCTest
@testable import KabeCore

final class WallpaperProjectTests: XCTestCase {
    func testParsesCompleteProjectJSONAndAllUserPropertyTypes() throws {
        let project = try WallpaperProject(jsonString: Self.completeProjectJSON)

        XCTAssertEqual(project.title, "Complete Test Wallpaper")
        XCTAssertEqual(project.description, "A full fixture")
        XCTAssertEqual(project.type, .scene)
        XCTAssertEqual(project.file, "scene.json")
        XCTAssertEqual(project.preview, "preview.gif")
        XCTAssertEqual(project.workshopID, "987654321")
        XCTAssertEqual(project.contentRating, "Everyone")
        XCTAssertEqual(project.tags, ["Anime", "Nature"])
        XCTAssertEqual(project.visibility, "public")
        XCTAssertEqual(project.dependency, "12345")
        XCTAssertEqual(project.author, "Fixture Author")
        XCTAssertEqual(project.version, 3)
        XCTAssertEqual(project.workshopURL, "https://example.invalid/item")
        XCTAssertEqual(project.approved, true)
        XCTAssertTrue(project.general.supportsAudioProcessing)
        XCTAssertTrue(project.general.supportsVideo)
        XCTAssertEqual(project.general.properties.count, 11)

        let group = try XCTUnwrap(project.general.properties["groupMain"])
        XCTAssertEqual(group.type, .group)
        XCTAssertEqual(group.order, 0)
        XCTAssertEqual(group.text, "ui_main_group")

        let enabled = try XCTUnwrap(project.general.properties["enableEffects"])
        XCTAssertEqual(enabled.type, .bool)
        XCTAssertEqual(enabled.value, .bool(true))

        let strength = try XCTUnwrap(project.general.properties["strength"])
        XCTAssertEqual(strength.type, .slider)
        XCTAssertEqual(strength.value, .number(75))
        XCTAssertEqual(strength.minimum, 0)
        XCTAssertEqual(strength.maximum, 100)
        XCTAssertEqual(strength.min, 0)
        XCTAssertEqual(strength.max, 100)
        XCTAssertEqual(strength.step, 0.5)
        XCTAssertEqual(strength.precision, 1)
        XCTAssertFalse(strength.editable)
        XCTAssertEqual(strength.condition, "enableEffects.value == true")

        let tint = try XCTUnwrap(project.general.properties["tint"])
        XCTAssertEqual(tint.type, .color)
        XCTAssertEqual(tint.value, .color(r: 0.1, g: 0.2, b: 0.3))

        let mode = try XCTUnwrap(project.general.properties["mode"])
        XCTAssertEqual(mode.type, .combo)
        XCTAssertEqual(mode.value, .number(1))
        XCTAssertEqual(mode.options.count, 2)
        XCTAssertEqual(mode.options[0].label, "ui_mode_a")
        XCTAssertEqual(mode.options[0].value, .number(1))
        XCTAssertEqual(mode.options[1].value, .string("two"))
        XCTAssertEqual(mode.options[1].condition, "enableEffects.value == true")

        XCTAssertEqual(project.general.properties["note"]?.type, .text)
        XCTAssertEqual(project.general.properties["name"]?.type, .textinput)
        XCTAssertEqual(project.general.properties["name"]?.value, .string("hello"))
        XCTAssertEqual(project.general.properties["imageFile"]?.type, .file)
        XCTAssertEqual(project.general.properties["imageFile"]?.value, .string("images/a.png"))
        XCTAssertEqual(project.general.properties["mediaDir"]?.type, .directory)
        XCTAssertEqual(project.general.properties["replaceTexture"]?.type, .scenetexture)
        XCTAssertEqual(project.general.properties["replaceTexture"]?.value, .string("textures/a.tex"))
        XCTAssertEqual(project.general.properties["hiddenWhenModeOne"]?.condition, "mode.value == 2")
    }

    func testLocalizationResolutionAndCodableRoundTrip() throws {
        let project = try WallpaperProject(jsonString: Self.completeProjectJSON)

        XCTAssertEqual(project.localizedText("ui_main_group", locale: "en-US"), "Main Group")
        XCTAssertEqual(project.localizedText("ui_main_group", locale: "zh-CHS"), "主分组")
        XCTAssertEqual(project.localizedPropertyText(for: "tint", locale: "zh-CHS"), "颜色")
        XCTAssertEqual(project.localizedText("not_a_key", locale: "en-US"), "not_a_key")

        let encoded = try JSONEncoder().encode(project)
        let decoded = try JSONDecoder().decode(WallpaperProject.self, from: encoded)
        XCTAssertEqual(decoded, project)
    }

    func testUserPropertySetOverridesOrderingAndVisibility() throws {
        let project = try WallpaperProject(jsonString: Self.completeProjectJSON)
        var set = UserPropertySet(project: project)

        XCTAssertEqual(set.orderedKeys.first, "groupMain")
        XCTAssertTrue(set.isVisible("strength"))
        XCTAssertFalse(set.isVisible("hiddenWhenModeOne"))
        XCTAssertEqual(set.value(for:"strength"), .number(75))
        XCTAssertFalse(set.hasOverride(for:"strength"))

        try set.setValue(.number(10), for: "STRENGTH")
        XCTAssertEqual(set.value(for:"strength"), .number(10))
        XCTAssertTrue(set.hasOverride(for:"strength"))

        try set.setValue(.bool(false), for: "enableEffects")
        XCTAssertFalse(set.isVisible("strength"))

        try set.setValue(.number(2), for: "mode")
        XCTAssertTrue(set.isVisible("hiddenWhenModeOne"))

        set.clearOverride(for: "strength")
        XCTAssertEqual(set.value(for:"strength"), .number(75))
        XCTAssertThrowsError(try set.setValue(.color(r: 1, g: 0, b: 0), for: "strength"))
        XCTAssertThrowsError(try set.setValue(.string("x"), for: "groupMain"))

        let initialized = UserPropertySet(project: project, overrides: ["STRENGTH": .number(33)])
        XCTAssertEqual(initialized.value(for:"strength"), .number(33))

        let mode = try XCTUnwrap(project.general.properties["mode"])
        XCTAssertEqual(set.localizedOptionLabel(for: mode.options[0], locale: "zh-CHS"), "模式 A")
        XCTAssertEqual(set.localizedText(for:"tint", locale:"en-US"), "Color")
    }

    func testConditionEvaluatorComparisonsLogicAndMalformedInput() {
        let values: [String: UserPropertyValue] = [
            "showClock": .bool(true),
            "mode": .number(2),
            "name": .string("abc"),
            "zero": .number(0),
        ]

        XCTAssertTrue(UserPropertyConditionEvaluator.evaluate("showClock.value == true", values: values))
        XCTAssertTrue(UserPropertyConditionEvaluator.evaluate("mode.value == 2", values: values))
        XCTAssertTrue(UserPropertyConditionEvaluator.evaluate("mode.value != 3", values: values))
        XCTAssertTrue(UserPropertyConditionEvaluator.evaluate("mode.value === 2", values: values))
        XCTAssertTrue(UserPropertyConditionEvaluator.evaluate("mode.value !== 3", values: values))
        XCTAssertTrue(UserPropertyConditionEvaluator.evaluate("mode.value >= 2 && name.value == 'abc'", values: values))
        XCTAssertTrue(UserPropertyConditionEvaluator.evaluate("(mode.value == 1) || showClock.value", values: values))
        XCTAssertTrue(UserPropertyConditionEvaluator.evaluate("!zero.value", values: values))
        XCTAssertTrue(UserPropertyConditionEvaluator.evaluate("name.value == \"abc\"", values: values))
        XCTAssertFalse(UserPropertyConditionEvaluator.evaluate("missing.value", values: values))
        XCTAssertFalse(UserPropertyConditionEvaluator.evaluate("mode.value == 3", values: values))
        XCTAssertFalse(UserPropertyConditionEvaluator.evaluate("+++", values: values))
        XCTAssertTrue(UserPropertyConditionEvaluator.evaluate("", values: values))
    }

    func testStringNumberConditionCoercion() {
        let values: [String: UserPropertyValue] = [
            "combo": .string("2"),
            "truthyString": .string("true"),
        ]
        XCTAssertTrue(UserPropertyConditionEvaluator.evaluate("combo.value == 2", values: values))
        XCTAssertTrue(UserPropertyConditionEvaluator.evaluate("truthyString.value == true", values: values))
    }

    func testJavaScriptTernaryAndTextMutationConditions() {
        let toggleCondition =
            "clock_enable.value ? clock_enable.text = clock_enable.text.replace('Disabled','Enabled') : clock_enable.text = clock_enable.text.replace('Enabled','Disabled')"
        let childCondition =
            "background_enable.value && !(background_type.value == 1) ? background_effect.value ? background_effect.text = background_effect.text.replace('Disabled','Enabled') : background_effect.text = background_effect.text.replace('Enabled','Disabled') : false"

        let texts = [
            "clock_enable": "Clock : Disabled",
            "background_effect": "Effects : Disabled",
        ]
        let offValues: [String: UserPropertyValue] = [
            "clock_enable": .bool(false),
            "background_enable": .bool(false),
            "background_type": .number(2),
            "background_effect": .bool(false),
        ]
        XCTAssertTrue(UserPropertyConditionEvaluator.evaluate(toggleCondition, values: offValues, texts: texts))
        XCTAssertFalse(UserPropertyConditionEvaluator.evaluate(childCondition, values: offValues, texts: texts))

        let onValues: [String: UserPropertyValue] = [
            "clock_enable": .bool(true),
            "background_enable": .bool(true),
            "background_type": .number(2),
            "background_effect": .bool(true),
        ]
        let evaluated = UserPropertyConditionEvaluator.evaluateWithText(
            toggleCondition, key: "clock_enable", values: onValues, texts: texts
        )
        XCTAssertTrue(evaluated.visible)
        XCTAssertEqual(evaluated.updatedText, "Clock : Enabled")
        XCTAssertTrue(UserPropertyConditionEvaluator.evaluate(childCondition, values: onValues, texts: texts))
    }

    static let completeProjectJSON = #"""
    {
      "title": "Complete Test Wallpaper",
      "description": "A full fixture",
      "type": "Scene",
      "file": "scene.json",
      "preview": "preview.gif",
      "workshopid": 987654321,
      "contentrating": "Everyone",
      "tags": ["Anime", "Nature"],
      "visibility": "public",
      "dependency": 12345,
      "author": "Fixture Author",
      "version": 3,
      "workshopurl": "https://example.invalid/item",
      "approved": true,
      "general": {
        "supportsaudioprocessing": true,
        "supportsvideo": true,
        "localization": {
          "en-us": {
            "ui_main_group": "Main Group",
            "ui_color": "Color",
            "ui_mode_a": "Mode A"
          },
          "zh-chs": {
            "ui_main_group": "主分组",
            "ui_color": "颜色",
            "ui_mode_a": "模式 A"
          }
        },
        "properties": {
          "groupMain": {
            "type": "group",
            "text": "ui_main_group",
            "order": 0
          },
          "enableEffects": {
            "type": "bool",
            "text": "Enable effects",
            "value": true,
            "order": 1
          },
          "strength": {
            "type": "slider",
            "text": "Strength",
            "value": "75",
            "min": 0,
            "max": 100,
            "step": 0.5,
            "precision": 1,
            "editable": false,
            "order": 2,
            "condition": "enableEffects.value == true"
          },
          "tint": {
            "type": "color",
            "text": "ui_color",
            "value": "0.1 0.2 0.3",
            "order": 3
          },
          "mode": {
            "type": "combo",
            "text": "Mode",
            "value": 1,
            "order": 4,
            "options": [
              { "label": "ui_mode_a", "value": 1 },
              { "label": "B", "value": "two", "condition": "enableEffects.value == true" }
            ]
          },
          "note": {
            "type": "text",
            "text": "Static note",
            "order": 5
          },
          "name": {
            "type": "textinput",
            "text": "Name",
            "value": "hello",
            "order": 6
          },
          "imageFile": {
            "type": "file",
            "text": "Image",
            "value": "images/a.png",
            "order": 7
          },
          "mediaDir": {
            "type": "directory",
            "text": "Media",
            "value": "media",
            "order": 8
          },
          "replaceTexture": {
            "type": "scenetexture",
            "text": "Texture",
            "value": "textures/a.tex",
            "order": 9
          },
          "hiddenWhenModeOne": {
            "type": "bool",
            "text": "Hidden",
            "value": false,
            "order": 10,
            "condition": "mode.value == 2"
          }
        }
      }
    }
    """#
}
