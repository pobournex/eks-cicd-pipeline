package com.example;

public class App {

    public static int add(int a, int b) {
        return a + b;
    }

    public static String greet(String name) {
        if (name == null || name.isBlank()) {
            return "Hello, world!";
        }
        return "Hello, " + name + "!";
    }

    public static void main(String[] args) {
        System.out.println(greet("Jenkins"));
    }
}