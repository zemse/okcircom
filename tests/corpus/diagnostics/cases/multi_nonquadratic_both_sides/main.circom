pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    signal s[2];
    signal t[2];
    s[0] <== a;
    s[1] <== a;
    t[0] <== a;
    t[1] <== a;
    s[a] * s[a] === t[a] * t[a];
    o <== a;
}
component main = T();
