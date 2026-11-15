pragma circom 2.0.0;
template T() {
    signal input a;
    signal output c;
    var m = 8444461749428370424248824938781546531375899335154063827935233455917409239041;
    var x = 1 / m;
    c <== a * x;
}

component main = T();
