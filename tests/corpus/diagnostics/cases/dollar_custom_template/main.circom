pragma circom 2.2.3;
pragma custom_templates;
template custom C$g() { signal input a; signal output b; b <-- a; }
template T() { signal input x; signal output y; component c = C$g(); c.a <== x; y <== c.b; }
component main = T();
