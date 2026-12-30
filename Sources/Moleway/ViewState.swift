import SwiftUI

/// 与 SwiftUI `@State` 等价的本地状态属性包装器。
/// 本机 Command Line Tools 工具链缺少 SwiftUIMacros 插件，不能用 `@State` 宏；
/// 这里直接转发到 SwiftUICore 的 `State` 动态属性实现，行为保持一致。
@propertyWrapper
struct ViewState<Value>: DynamicProperty {
    private var base: SwiftUI.State<Value>

    init(wrappedValue: Value) {
        base = SwiftUI.State(wrappedValue: wrappedValue)
    }

    init(initialValue: Value) {
        base = SwiftUI.State(initialValue: initialValue)
    }

    var wrappedValue: Value {
        get { base.wrappedValue }
        nonmutating set { base.wrappedValue = newValue }
    }

    var projectedValue: Binding<Value> {
        base.projectedValue
    }

    static func _makeProperty<V>(
        in buffer: inout _DynamicPropertyBuffer,
        container: _GraphValue<V>,
        fieldOffset: Int,
        inputs: inout _GraphInputs
    ) {
        SwiftUI.State<Value>._makeProperty(
            in: &buffer,
            container: container,
            fieldOffset: fieldOffset,
            inputs: &inputs
        )
    }
}
