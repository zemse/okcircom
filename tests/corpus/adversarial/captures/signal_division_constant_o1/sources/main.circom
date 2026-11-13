pragma circom 2.2.3;

// Division of a signal expression by a known value multiplies by the inverse.
template T() {
    signal input a;
    signal input b;
    signal output o;
    signal output p;
    o <== (a + b) / 2;
    p <== a * b / -3;
}

component main = T();
