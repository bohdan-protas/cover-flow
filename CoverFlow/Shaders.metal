#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

[[ stitchable ]] half4 reflectionEffect(
                                        float2 position,
                                        SwiftUI::Layer layer,
                                        float cardHeight,
                                        float reflectionGap,
                                        float fade,
                                        float dim
                                        ) {
    if (position.y <= cardHeight) {
        return layer.sample(position);
    }
    
    float start = cardHeight + reflectionGap;
    
    if (position.y < start) {
        return half4(0);
    }
    
    float poY = position.y - start;
    float2 pos = float2(position.x, cardHeight - poY);
    
    if (pos.y < 0.0) {
        return half4(0);
    }
    
    float progress = poY / cardHeight;
    float alpha = pow(1.0 - clamp(progress, 0.0, 1.0), fade);
    
    half4 color = (layer.sample(pos) * alpha) * half4(dim);
    
    return color;
}
