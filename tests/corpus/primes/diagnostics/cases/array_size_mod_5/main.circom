pragma circom 2.0.0;
template T() {
    signal input a;
    signal output c;
    signal s[-1 % 5 + 1];
    s[0] <== a;
    c <== s[0] * a;
}

component main = T();
