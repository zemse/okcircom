pragma circom 2.2.3;

function f(x) {
    if (x > 0) {
        return [1, 2];
    }
    return 3;
}

template T() {
    signal input a;
    signal output o;
    o <== a * f(1);
}

component main = T();
