pragma circom 2.2.3;

// Every log argument form: strings, known values, signals, expressions and an empty log.
template LogForms(n) {
    signal input a;
    signal output o;
    log("n is", n, "and n squared", n * n);
    log();
    log(a);
    log("a+1", a + 1, "-1", -1);
    var big = 0xFFFFFFFFFFFFFFFFFFFFFFFF;
    log(big, "", n \ 2);
    o <== a * a;
    log("o", o);
}

component main = LogForms(5);
