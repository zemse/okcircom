pragma circom 2.0.0;
template T() {
    signal input a;
    signal output c;
    var m = 52435875175126190479447740508185965837690552500527637822603658699938581184513;
    var x = 1 / m;
    c <== a * x;
}

component main = T();
