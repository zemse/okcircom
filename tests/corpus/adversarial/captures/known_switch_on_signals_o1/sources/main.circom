pragma circom 2.2.3;

// Conditional expressions with known conditions choosing signal expressions.
template Switch(n) {
    signal input a;
    signal input b;
    signal output o;
    signal output p;
    o <== n > 1 ? a * b : a + b;
    p <== n == 0 ? a : (n == 2 ? b * b : a * a);
}

component main = Switch(2);
