#include <CoreImage/CoreImage.h>

extern "C" {
    namespace coreimage {
        float4 vncBrightness(sample_t color, float gain) {
            if (gain <= 1.0) {
                return color;
            }

            float alpha = color.a;
            float3 base = color.rgb / max(alpha, 0.0001);
            float brightness = max(base.r, max(base.g, base.b));
            float highlightWeight = smoothstep(0.18, 0.82, brightness);
            float appliedGain = mix(1.0, gain, highlightWeight);
            float3 boosted = color.rgb * appliedGain;

            float amount = 1.0 + (appliedGain - 1.0) * 0.5;
            float outputLuma = dot(boosted, float3(0.2126, 0.7152, 0.0722));
            boosted = max(mix(float3(outputLuma), boosted, amount), float3(0.0));
            return float4(boosted, alpha);
        }
    }
}
