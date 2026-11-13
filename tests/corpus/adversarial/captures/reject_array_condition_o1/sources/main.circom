pragma circom 2.2.3;

template T() {
    signal input a;
    signal output o;
    var arr[2] = [1, 2];
    if (arr) {
        o <== a;
    } else {
        o <== a * a;
    }
}

component main = T();
