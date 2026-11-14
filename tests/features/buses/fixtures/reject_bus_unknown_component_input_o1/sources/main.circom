pragma circom 2.2.3;
bus P() { signal x; signal y; }
template C() { input P() p; signal output z; z <== p.x * p.y; }
template T() {
    signal input i;
    signal input a;
    signal output o;
    component c[2];
    c[0] = C(); c[1] = C();
    c[i].p.x <-- a;
    o <== c[0].z;
}
component main = T();
