pragma circom 2.2.3;

// The right-pointing forms `==>` and `-->`, against `<==`, `<--` and `===`.
template Forward() {
    signal input a;
    signal input b;
    signal output c;
    signal output d;
    signal t;
    a * b ==> c;
    a + b --> t;
    t === a + b;
    c + t ==> d;
}

component main = Forward();
