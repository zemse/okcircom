pragma circom 2.2.3;
pragma custom_templates;
template custom C$x(n) { signal input a; signal output b; b <-- a * n[1]; }
template T() { signal input a; signal output b; component c = C$x([2, 3]); c.a <== a; b <== c.b; }
component main = T();
